import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// Connects to every server of `TestServer.mysqlFamily`, the baseline
/// MySQL and MariaDB from `BERRYDB_TEST_MYSQL` and `BERRYDB_TEST_MARIADB`
/// and the newest from `BERRYDB_TEST_MYSQL97`, `BERRYDB_TEST_MYSQL2610` and
/// `BERRYDB_TEST_MARIADB131`, and runs the same three checks on each; skipped
/// when no variable is set. Each case is named after the variable its server
/// was read from, so a log line says which engine and release a failure
/// belongs to.
///
/// `scripts/test-docker.sh` reads the `MySQLFamilySmokeTests VERSION()` line
/// this suite prints once per server: a case that never ran prints nothing,
/// and a parameterized suite whose argument list shrinks still passes, so the
/// line is the only evidence that each server was reached.
@Suite("MySQL family smoke", .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLFamilySmokeTests {
    private func connect(_ server: TestServer) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql,
            name: server.label,
            host: server.host,
            port: server.port,
            username: server.username,
            password: server.password,
            database: server.database
        ))
    }

    @Test(arguments: TestServer.mysqlFamily)
    func reportsServerVersion(server: TestServer) async throws {
        let conn = try await connect(server)
        defer { Task { await conn.close() } }
        let harness = DriverConformance { conn }
        let result = try await harness.drain(conn.execute("SELECT VERSION()"))
        let version = try #require(result.rows.first?.first?.displayString)
        print("MySQLFamilySmokeTests VERSION() \(server.label): \(version)")
        #expect(!version.isEmpty)
    }

    /// Column types both engines define alike. JSON is left out: MariaDB's
    /// JSON is an alias for `LONGTEXT COLLATE utf8mb4_bin`
    /// (https://mariadb.com/docs/server/reference/data-types/string-data-types/json),
    /// not the JSON column type of MySQL that `MySQLConformanceTests` reads.
    @Test(arguments: TestServer.mysqlFamily)
    func roundTripsBasicTypes(server: TestServer) async throws {
        let harness = DriverConformance { try await connect(server) }
        try await harness.checkRoundTrip(
            setup: [
                """
                CREATE TEMPORARY TABLE berry_family_types (
                    i int, i8 bigint, d double, num decimal(12,4),
                    t varchar(100), bin blob, dt datetime, n varchar(10)
                )
                """,
                """
                INSERT INTO berry_family_types VALUES (
                    7, 9007199254740993, 2.5, '12345.6789',
                    'xin chào', X'DEADBEEF', '2026-01-02 03:04:05', NULL
                )
                """,
            ],
            select: "SELECT * FROM berry_family_types",
            expectedColumnCount: 8
        ) { row in
            guard case .int(7) = row[0] else { throw ConformanceFailure("int: \(row[0])") }
            guard case .int(9_007_199_254_740_993) = row[1] else {
                throw ConformanceFailure("bigint: \(row[1])")
            }
            guard case .double(2.5) = row[2] else { throw ConformanceFailure("double: \(row[2])") }
            guard case .decimal(let dec) = row[3], dec.contains("12345.6789") else {
                throw ConformanceFailure("decimal must stay verbatim: \(row[3])")
            }
            guard case .text("xin chào") = row[4] else { throw ConformanceFailure("varchar: \(row[4])") }
            guard case .bytes(Data([0xDE, 0xAD, 0xBE, 0xEF])) = row[5] else {
                throw ConformanceFailure("blob: \(row[5])")
            }
            guard case .timestamp = row[6] else { throw ConformanceFailure("datetime: \(row[6])") }
            guard case .null = row[7] else { throw ConformanceFailure("null: \(row[7])") }
        }
    }

    /// Parameters bind only on the read-only path, so the connection prepares
    /// it first, as `MySQLReadOnlyTests` does.
    @Test(arguments: TestServer.mysqlFamily)
    func runsAStatementWithParameters(server: TestServer) async throws {
        let conn = try await connect(server)
        defer { Task { await conn.close() } }
        try await conn.prepareReadOnly()
        let harness = DriverConformance { conn }
        let result = try await harness.drain(conn.executeReadOnly(
            "SELECT ? + 0, ?", parameters: [.int(9_000_000_000), .text("x")], timeout: .seconds(30)
        ))
        #expect(result.rows.first?.map(\.displayString) == ["9000000000", "x"])
    }
}

@Suite("MySQL family list")
struct MySQLFamilyListTests {
    @Test func listsTheServersWhoseVariableIsSetInOrder() {
        let family = TestServer.family(
            ["BERRYDB_TEST_MYSQL", "BERRYDB_TEST_MARIADB"],
            environment: [
                "BERRYDB_TEST_MARIADB": "127.0.0.1:33079:root:pw:db",
                "BERRYDB_TEST_MYSQL": "127.0.0.1:33069:root:pw:db",
            ]
        )
        #expect(family.map(\.label) == ["BERRYDB_TEST_MYSQL", "BERRYDB_TEST_MARIADB"])
        #expect(family.map(\.port) == [33069, 33079])
    }

    @Test func leavesOutAnUnsetOrMalformedVariable() {
        let family = TestServer.family(
            ["BERRYDB_TEST_MYSQL", "BERRYDB_TEST_MARIADB"],
            environment: ["BERRYDB_TEST_MYSQL": "127.0.0.1:not-a-port:root:pw"]
        )
        #expect(family.isEmpty)
    }

    /// Swift Testing names a parameterized case after its argument's
    /// description, and the password must not be part of a test log.
    @Test func describesAServerByItsVariableOnly() throws {
        let server = try #require(TestServer.fromEnv(
            "BERRYDB_TEST_MARIADB", environment: ["BERRYDB_TEST_MARIADB": "127.0.0.1:33079:root:secret:db"]
        ))
        #expect(String(describing: server) == "BERRYDB_TEST_MARIADB")
    }
}
