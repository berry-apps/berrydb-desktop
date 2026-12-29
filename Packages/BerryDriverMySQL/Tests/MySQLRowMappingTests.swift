import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// Runs against a real server from `BERRYDB_TEST_MYSQL`, MySQL or MariaDB;
/// skipped when the variable is unset.
@Suite("MySQL rows read by position", .enabled(if: TestServer.mysql != nil))
struct MySQLRowMappingTests {
    private static func config() -> ConnectionConfig {
        let server = TestServer.mysql!
        return ConnectionConfig(
            driver: .mysql, name: "row-mapping", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
    }

    private func drain(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in stream {
            if case let .rows(batch) = event { rows += batch }
        }
        return rows
    }

    /// Result columns may share a name, and a table; each keeps its own
    /// value. `execute(_:)` reads rows sent with the prepared-statement
    /// protocol, `queryAll(_:)` rows sent as text, and `executeReadOnly`
    /// rows of the same prepared-statement path inside its own transaction.
    @Test func columnsThatShareANameKeepTheirOwnValues() async throws {
        let connection = try await MySQLDriverConnection(config: Self.config())
        let readOnly = try await MySQLDriverConnection(config: Self.config())
        defer { Task { await connection.close(); await readOnly.close() } }
        try await readOnly.prepareReadOnly()
        let cases: [(sql: String, rows: [[BerryValue]])] = [
            ("SELECT 1 AS n, 2 AS n", [[.int(1), .int(2)]]),
            ("SELECT d.x AS v, d.y AS v FROM (SELECT 1 AS x, 'b' AS y) d", [[.int(1), .text("b")]]),
            ("SELECT 1 AS n, NULL AS n", [[.int(1), .null]]),
        ]

        for (sql, rows) in cases {
            let executed = try await drain(connection.execute(sql))
            let asText = try await connection.queryAll(sql)
            let readOnlyRows = try await drain(readOnly.executeReadOnly(sql, timeout: .seconds(30)))

            #expect(executed == rows, "execute: \(sql)")
            #expect(asText == rows, "text protocol: \(sql)")
            #expect(readOnlyRows == rows, "read-only: \(sql)")
        }
    }

    /// The prepared-statement protocol sends an integer in its column's
    /// width with no sign of its own; MySQLNIO 1.9.1 reads it as unsigned
    /// only when the column definition's UNSIGNED flag is passed to
    /// `MySQLData` (`MySQLData.int`). Read as signed, TINYINT UNSIGNED 200
    /// is -56.
    @Test func unsignedIntegersKeepTheirValue() async throws {
        let connection = try await MySQLDriverConnection(config: Self.config())
        defer { Task { await connection.close() } }
        let table = "row_mapping_" + UUID().uuidString.prefix(8).lowercased()
        _ = try await drain(connection.execute(
            "CREATE TEMPORARY TABLE \(table) (t TINYINT UNSIGNED, s SMALLINT UNSIGNED, i INT UNSIGNED)"
        ))
        _ = try await drain(connection.execute("INSERT INTO \(table) VALUES (200, 65000, 4000000000)"))

        let rows = try await drain(connection.execute("SELECT t, s, i FROM \(table)"))

        _ = try? await drain(connection.execute("DROP TEMPORARY TABLE \(table)"))
        #expect(rows == [[.int(200), .int(65_000), .int(4_000_000_000)]])
    }

    /// From 9223372036854775808 on, a number is no longer an `Int64`.
    @Test func theLargestUnsignedNumbersAreRead() async throws {
        let connection = try await MySQLDriverConnection(config: Self.config())
        defer { Task { await connection.close() } }
        let table = "row_mapping_" + UUID().uuidString.prefix(8).lowercased()
        _ = try await drain(connection.execute("CREATE TEMPORARY TABLE \(table) (n BIGINT UNSIGNED)"))
        _ = try await drain(connection.execute(
            "INSERT INTO \(table) VALUES (9223372036854775807), (9223372036854775808), (18446744073709551615)"
        ))
        let sql = "SELECT n FROM \(table) ORDER BY n"
        let expected: [[BerryValue]] = [
            [.int(.max)], [.decimal("9223372036854775808")], [.decimal("18446744073709551615")],
        ]
        #expect(try await drain(connection.execute(sql)) == expected)
        #expect(try await connection.queryAll(sql) == expected)
        _ = try? await drain(connection.execute("DROP TEMPORARY TABLE \(table)"))
    }

    /// A `bit` arrives as its bytes, the highest first, in both protocols.
    @Test func bitsAreReadAsTheirNumber() async throws {
        let connection = try await MySQLDriverConnection(config: Self.config())
        defer { Task { await connection.close() } }
        let table = "row_mapping_" + UUID().uuidString.prefix(8).lowercased()
        _ = try await drain(connection.execute("CREATE TEMPORARY TABLE \(table) (a BIT(1), b BIT(8), c BIT(12), d BIT(64))"))
        _ = try await drain(connection.execute(
            "INSERT INTO \(table) VALUES (1, 53, 261, 5), (0, 200, 0, 18446744073709551615)"
        ))
        let sql = "SELECT * FROM \(table) ORDER BY a DESC"
        let expected: [[BerryValue]] = [
            [.int(1), .int(53), .int(261), .int(5)], [.int(0), .int(200), .int(0), .decimal("18446744073709551615")],
        ]
        #expect(try await drain(connection.execute(sql)) == expected)
        #expect(try await connection.queryAll(sql) == expected)
        _ = try? await drain(connection.execute("DROP TEMPORARY TABLE \(table)"))
    }

    /// A `TIME` is no time of day, and a date with a zero in it is no day: both
    /// are shown as the server writes them.
    @Test func timesAndZeroDatesAreShownAsTheyAre() async throws {
        let connection = try await MySQLDriverConnection(config: Self.config())
        defer { Task { await connection.close() } }
        _ = try await drain(connection.execute("SET SESSION sql_mode = ''"))
        let table = "row_mapping_" + UUID().uuidString.prefix(8).lowercased()
        _ = try await drain(connection.execute("CREATE TEMPORARY TABLE \(table) (id INT, t TIME(3), at DATETIME(6), day DATE, e ENUM('b','a'))"))
        _ = try await drain(connection.execute(
            "INSERT INTO \(table) VALUES (1, '-100:02:03.25', 0, 0, 'a'), (2, 0, '2024-00-10 01:02:03.5', '2024-00-10', 'b'), "
                + "(3, '838:59:59', '2024-01-02 03:04:05.123456', '2024-01-02', NULL)"
        ))
        let sql = "SELECT t, at, day, e FROM \(table) ORDER BY id"
        let shown = try await drain(connection.execute(sql)).map { $0.map(\.displayString) }
        #expect(shown == [
            ["-100:02:03.250", "0000-00-00 00:00:00", "0000-00-00", "a"],
            ["00:00:00", "2024-00-10 01:02:03.500000", "2024-00-10", "b"],
            ["838:59:59", "2024-01-02T03:04:05.123456", "2024-01-02", nil],
        ])
        let sentAsText = try await connection.queryAll(sql).map { $0.map(\.displayString) }
        #expect(sentAsText == [
            ["-100:02:03.250", "0000-00-00 00:00:00.000000", "0000-00-00", "a"],
            ["00:00:00.000", "2024-00-10 01:02:03.500000", "2024-00-10", "b"],
            ["838:59:59.000", "2024-01-02T03:04:05.123456", "2024-01-02", nil],
        ])
    }

    /// As the server writes them, in both protocols: a `Date` rounds the first
    /// to the year 10000, and a formatter takes the third for a day in the
    /// Julian calendar.
    @Test func timesFarFromTodayAreShownAsTheyAre() async throws {
        let connection = try await MySQLDriverConnection(config: Self.config())
        defer { Task { await connection.close() } }
        let table = "row_mapping_" + UUID().uuidString.prefix(8).lowercased()
        let stored = [
            "9999-12-31 23:59:59.999999", "2200-01-01 00:00:00.123457", "1500-01-01 00:00:00.000001", "0001-01-01 00:00:00.500000",
        ]
        _ = try await drain(connection.execute("CREATE TEMPORARY TABLE \(table) (at DATETIME(6) PRIMARY KEY)"))
        for text in stored { _ = try await drain(connection.execute("INSERT INTO \(table) VALUES ('\(text)')")) }
        for text in stored {
            let value = BerryValue.text(text)
            let sql = "SELECT at FROM \(table) WHERE at = \(MySQLDialect().literal(value))"
            #expect(try await drain(connection.execute(sql)) == [[value]])
            #expect(try await connection.queryAll(sql) == [[value]])
        }
    }
}
