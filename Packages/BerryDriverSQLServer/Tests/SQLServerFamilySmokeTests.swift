import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Connects to every server of `TestServer.sqlServerFamily`, the baseline
/// SQL Server from `BERRYDB_TEST_SQLSERVER` and the newest from
/// `BERRYDB_TEST_MSSQL2025`, and runs the same checks on each; skipped when
/// neither variable is set. `SQLServerConformanceTests` stays on the baseline
/// release only, so this suite is what reaches the newest one.
///
/// The type name contains `SQLServer` so that the `--filter SQLServer
/// --no-parallel` step of `scripts/test-docker.sh` runs it. `.serialized`
/// for the reason `SQLServerConformanceTests` gives: DB-Library's error and
/// message handlers are process-global, and the cases of a parameterized
/// test otherwise run concurrently.
///
/// `scripts/test-docker.sh` reads the `SQLServerFamilySmokeTests @@VERSION`
/// line this suite prints once per server: a parameterized suite whose
/// argument list shrinks still passes, so the line is the evidence that each
/// server was reached.
@Suite("SQL Server family smoke", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerFamilySmokeTests {
    private func connect(_ server: TestServer) async throws -> SQLServerConnection {
        try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver,
            name: server.label,
            host: server.host,
            port: server.port,
            username: server.username,
            password: server.password,
            database: server.database
        ))
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func reportsServerVersion(server: TestServer) async throws {
        let conn = try await connect(server)
        defer { Task { await conn.close() } }
        let harness = DriverConformance { conn }
        let result = try await harness.drain(conn.execute("SELECT @@VERSION"))
        let version = try #require(result.rows.first?.first?.displayString)
        // @@VERSION spans several lines; the first names the release.
        let firstLine = version.split(whereSeparator: \.isNewline).first.map(String.init) ?? version
        print("SQLServerFamilySmokeTests @@VERSION \(server.label): \(firstLine)")
        #expect(version.hasPrefix("Microsoft SQL Server"))
    }

    /// The gate lets a connection through as `.undetermined` when it cannot
    /// read the probe's values, so a decode that returned `.unknown` or NULL
    /// would leave every server connecting, SQL Server 2008 R2 included,
    /// and the connection itself would not show it. This runs the probe
    /// through the same row decoder as `SQLServerConnection.checkServerVersion`
    /// and requires both values as text and a `.supported` decision.
    @Test(arguments: TestServer.sqlServerFamily)
    func versionProbeIsReadAndAccepted(server: TestServer) async throws {
        let conn = try await connect(server)
        defer { Task { await conn.close() } }
        let row = try #require(try await conn.queryAll(SQLServerVersionGate.probeSQL).first)
        try #require(row.count == 2)
        guard case .text(let version) = row[0], case .text(let edition) = row[1] else {
            Issue.record("probe values were not decoded as text: \(row)")
            return
        }
        #expect(SQLServerVersionGate.decide(productVersion: version, engineEdition: edition) == .supported)
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func roundTripsBasicTypes(server: TestServer) async throws {
        let harness = DriverConformance { try await connect(server) }
        try await harness.checkRoundTrip(
            setup: [
                """
                CREATE TABLE #berry_family_types (
                    b BIT, i8 BIGINT, f8 FLOAT, num NUMERIC(12,4),
                    t NVARCHAR(100), bin VARBINARY(16), dt DATETIME, n NVARCHAR(10) NULL
                )
                """,
                """
                INSERT INTO #berry_family_types VALUES (
                    1, 9007199254740993, 2.5, 12345.6789,
                    N'xin chào', 0xdeadbeef, '2026-01-02T03:04:05', NULL
                )
                """,
            ],
            select: "SELECT * FROM #berry_family_types",
            expectedColumnCount: 8
        ) { row in
            guard case .bool(true) = row[0] else { throw ConformanceFailure("bit: \(row[0])") }
            guard case .int(9_007_199_254_740_993) = row[1] else {
                throw ConformanceFailure("bigint: \(row[1])")
            }
            guard case .double(2.5) = row[2] else { throw ConformanceFailure("float: \(row[2])") }
            guard case .decimal(let dec) = row[3], dec.contains("12345.6") else {
                throw ConformanceFailure("numeric: \(row[3])")
            }
            guard case .text("xin chào") = row[4] else { throw ConformanceFailure("nvarchar: \(row[4])") }
            guard case .bytes(Data([0xDE, 0xAD, 0xBE, 0xEF])) = row[5] else {
                throw ConformanceFailure("varbinary: \(row[5])")
            }
            guard case .timestamp = row[6] else { throw ConformanceFailure("datetime: \(row[6])") }
            guard case .null = row[7] else { throw ConformanceFailure("null: \(row[7])") }
        }
    }
}
