import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

/// Connects to every server of `TestServer.postgresFamily`, the baseline
/// PostgreSQL from `BERRYDB_TEST_POSTGRES` and the newest from
/// `BERRYDB_TEST_POSTGRES19`, and runs the same three checks on each; skipped
/// when neither variable is set. `PostgresConformanceTests` stays on the
/// baseline release only, so this suite is what reaches the newest one.
///
/// `scripts/test-docker.sh` reads the `PostgresFamilySmokeTests version()`
/// line this suite prints once per server: a parameterized suite whose
/// argument list shrinks still passes, so the line is the evidence that each
/// server was reached.
@Suite("Postgres family smoke", .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresFamilySmokeTests {
    private func connect(_ server: TestServer) async throws -> PostgresDriverConnection {
        try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres,
            name: server.label,
            host: server.host,
            port: server.port,
            username: server.username,
            password: server.password,
            database: server.database
        ))
    }

    @Test(arguments: TestServer.postgresFamily)
    func reportsServerVersion(server: TestServer) async throws {
        let conn = try await connect(server)
        defer { Task { await conn.close() } }
        let harness = DriverConformance { conn }
        let result = try await harness.drain(conn.execute("SELECT version()"))
        let version = try #require(result.rows.first?.first?.displayString)
        print("PostgresFamilySmokeTests version() \(server.label): \(version)")
        #expect(version.hasPrefix("PostgreSQL"))
    }

    @Test(arguments: TestServer.postgresFamily)
    func roundTripsBasicTypes(server: TestServer) async throws {
        let harness = DriverConformance { try await connect(server) }
        try await harness.checkRoundTrip(
            setup: [
                """
                CREATE TEMP TABLE berry_family_types (
                    b bool, i8 bigint, f8 float8, num numeric(12,4),
                    t text, bin bytea, ts timestamptz, j jsonb, n text
                )
                """,
                """
                INSERT INTO berry_family_types VALUES (
                    true, 9007199254740993, 2.5, '12345.6789', 'xin chào',
                    '\\xdeadbeef', '2026-01-02T03:04:05Z', '{"k": 1}', NULL
                )
                """,
            ],
            select: "SELECT * FROM berry_family_types",
            expectedColumnCount: 9
        ) { row in
            guard case .bool(true) = row[0] else { throw ConformanceFailure("bool: \(row[0])") }
            guard case .int(9_007_199_254_740_993) = row[1] else {
                throw ConformanceFailure("bigint: \(row[1])")
            }
            guard case .double(2.5) = row[2] else { throw ConformanceFailure("float8: \(row[2])") }
            guard case .decimal(let dec) = row[3], dec.contains("12345.6789") else {
                throw ConformanceFailure("numeric must stay verbatim: \(row[3])")
            }
            guard case .text("xin chào") = row[4] else { throw ConformanceFailure("text: \(row[4])") }
            guard case .bytes(Data([0xDE, 0xAD, 0xBE, 0xEF])) = row[5] else {
                throw ConformanceFailure("bytea: \(row[5])")
            }
            guard case .timestamp(_, hasTimezone: true) = row[6] else {
                throw ConformanceFailure("timestamptz: \(row[6])")
            }
            guard case .json = row[7] else { throw ConformanceFailure("jsonb: \(row[7])") }
            guard case .null = row[8] else { throw ConformanceFailure("null: \(row[8])") }
        }
    }

    /// Parameters bind on the read-only path, so the connection prepares it
    /// first, as `MySQLFamilySmokeTests` does.
    @Test(arguments: TestServer.postgresFamily)
    func runsAStatementWithParameters(server: TestServer) async throws {
        let conn = try await connect(server)
        defer { Task { await conn.close() } }
        try await conn.prepareReadOnly()
        let harness = DriverConformance { conn }
        let result = try await harness.drain(conn.executeReadOnly(
            "SELECT $1::bigint + 0, $2::text", parameters: [.int(9_000_000_000), .text("x")], timeout: .seconds(30)
        ))
        #expect(result.rows.first?.map(\.displayString) == ["9000000000", "x"])
    }
}
