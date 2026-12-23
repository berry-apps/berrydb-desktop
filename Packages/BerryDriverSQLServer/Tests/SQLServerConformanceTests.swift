import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Runs against a real SQL Server from `BERRYDB_TEST_SQLSERVER`
/// (see Tests/docker/compose.yml); skipped when the env var is unset.
///
/// `.serialized`: FreeTDS DB-Library's error/message handlers are
/// process-global C function pointers (see `SQLServerRuntime`'s doc
/// comment) — Swift Testing runs `@Test`s within a suite CONCURRENTLY by
/// default, and a first attempt at that here produced an unexplained abrupt
/// process exit partway through the run (no final summary line, no crash
/// report captured), consistent with DB-Library not tolerating truly
/// concurrent multi-connection use despite being documented as safe for
/// "one thread per DBPROCESS." Same shared-global-state reasoning this
/// project already applies elsewhere (`WorkspaceKeyValueTests`,
/// `WorkspaceGraphTests`).
@Suite("SQL Server driver conformance", .enabled(if: TestServer.sqlServer != nil), .serialized)
struct SQLServerConformanceTests {
    private var harness: DriverConformance {
        DriverConformance {
            let server = TestServer.sqlServer!
            return try await SQLServerConnection(config: ConnectionConfig(
                driver: .sqlserver,
                name: "test",
                host: server.host,
                port: server.port,
                username: server.username,
                password: server.password,
                database: server.database
            ))
        }
    }

    private func run(
        _ events: AsyncThrowingStream<ResultEvent, Error>
    ) async throws -> (rowsAffected: Int64?, rows: [[BerryValue]]) {
        var affected: Int64?
        var rows: [[BerryValue]] = []
        for try await event in events {
            switch event {
            case .columns: break
            case .rows(let batch): rows += batch
            case .complete(let stats): affected = stats.rowsAffected
            }
        }
        return (affected, rows)
    }

    @Test func zeroAffectedIsZeroNotNil() async throws {
        let connection = try await harness.makeConnection()
        _ = try await run(connection.execute("CREATE TABLE #berry_zero (id INT)"))
        let update = try await run(connection.execute("UPDATE #berry_zero SET id = 1"))
        #expect(update.rowsAffected == 0)
        let insert = try await run(connection.execute("INSERT INTO #berry_zero VALUES (1), (2)"))
        #expect(insert.rowsAffected == 2)
        let ddl = try await run(connection.execute("ALTER TABLE #berry_zero ADD v INT NULL"))
        #expect(ddl.rowsAffected == nil)
        await connection.close()
    }

    /// The count is that of the statement alone, whatever a trigger changes,
    /// announces or returns, and also when the session announces no counts.
    @Test func triggerRowsDoNotInflateAffectedCount() async throws {
        let connection = try await harness.makeConnection()
        let counting = try #require(connection as? any AffectedRowCounting)
        let table = "berry_trigger_\(UUID().uuidString.prefix(8).lowercased())"
        _ = try await run(connection.execute("CREATE TABLE \(table) (id INT PRIMARY KEY, v INT NULL)"))
        _ = try await run(connection.execute("CREATE TABLE \(table)_log (v INT NULL)"))
        var failure: (any Error)?
        do {
            _ = try await run(connection.execute("INSERT INTO \(table) VALUES (1, 1), (2, 2), (3, 3)"))
            for trigger in [
                "INSERT INTO \(table)_log VALUES (1), (2), (3)", "DELETE FROM \(table)_log WHERE 1 = 0",
                "SET NOCOUNT ON; INSERT INTO \(table)_log VALUES (1), (2), (3)", "SELECT v FROM \(table)",
            ] {
                _ = try await run(connection.execute(
                    "CREATE OR ALTER TRIGGER \(table)_t ON \(table) AFTER UPDATE, DELETE AS BEGIN \(trigger) END"
                ))
                for nocount in ["OFF", "ON"] {
                    _ = try await run(connection.execute("SET NOCOUNT \(nocount)"))
                    for (id, expected) in [("1", 1), ("9", 0), ("1 OR id = 2", 2)] as [(String, Int64)] {
                        let sql = "UPDATE \(table) SET v = v + 1 WHERE id = \(id) -- comment"
                        let counted = try await run(counting.executeCountingRows(sql, in: nil))
                        #expect(counted.rowsAffected == expected, "\(trigger), NOCOUNT \(nocount), id \(id)")
                    }
                }
                _ = try await run(connection.execute("SET NOCOUNT OFF"))
            }
            // An error still ends the statement, and the connection goes on.
            await #expect(throws: DriverError.self) {
                _ = try await run(counting.executeCountingRows("UPDATE \(table) SET id = 1", in: nil))
            }
            let after = try await run(counting.executeCountingRows("DELETE FROM \(table) WHERE id = 3", in: nil))
            #expect(after.rowsAffected == 1)
        } catch {
            failure = error
        }
        _ = try? await run(connection.execute("DROP TABLE \(table)"))
        _ = try? await run(connection.execute("DROP TABLE \(table)_log"))
        await connection.close()
        if let failure { throw failure }
    }

    /// An empty string is a value. Read as NULL, it would be written back as
    /// one, and a condition on it would never hold.
    @Test func emptyValuesAreNotNull() async throws {
        let connection = try await harness.makeConnection()
        let read = try await run(connection.execute("""
            SELECT CAST('' AS VARCHAR(5)), CAST(N'' AS NVARCHAR(5)), CAST('' AS VARCHAR(MAX)), CAST(N'' AS NVARCHAR(MAX)),
                   CAST(0x AS VARBINARY(5)), CAST(NULL AS VARCHAR(5)), CAST(NULL AS VARCHAR(MAX)), CAST(NULL AS INT)
            """))
        #expect(read.rows == [[.text(""), .text(""), .text(""), .text(""), .bytes(Data()), .null, .null, .null]])
        await connection.close()
    }

    /// A `(max)` value is sent only up to `@@TEXTSIZE` bytes, so a longer one
    /// cannot be told from one that ends there.
    @Test func longTextIsCutAtTextSize() async throws {
        let connection = try await harness.makeConnection()
        let read = try await run(connection.execute("""
            SELECT @@TEXTSIZE, REPLICATE(CAST('a' AS VARCHAR(MAX)), 100000), REPLICATE(CAST(N'a' AS NVARCHAR(MAX)), 100000)
            """))
        let row = try #require(read.rows.first)
        #expect(row[0] == .int(4096))
        #expect(row[1].displayString?.count == 4096)
        #expect(row[2].displayString?.count == 2048)
        await connection.close()
    }

    @Test func typeRoundTrip() async throws {
        try await harness.checkRoundTrip(
            setup: [
                """
                CREATE TABLE #berry_types (
                    b BIT, i2 SMALLINT, i8 BIGINT, f8 FLOAT,
                    num NUMERIC(12,4), t NVARCHAR(100), bin VARBINARY(16),
                    dt DATETIME, n NVARCHAR(10) NULL
                )
                """,
                """
                INSERT INTO #berry_types VALUES (
                    1, 7, 9007199254740993, 2.5,
                    12345.6789, N'xin chào', 0xdeadbeef,
                    '2026-01-02T03:04:05', NULL
                )
                """,
            ],
            select: "SELECT * FROM #berry_types",
            expectedColumnCount: 9
        ) { row in
            guard case .bool(true) = row[0] else { throw ConformanceFailure("bit: \(row[0])") }
            guard case .int(7) = row[1] else { throw ConformanceFailure("smallint: \(row[1])") }
            // Value above 2^53 — must survive without Double round-trip loss.
            guard case .int(9_007_199_254_740_993) = row[2] else {
                throw ConformanceFailure("bigint: \(row[2])")
            }
            guard case .double(2.5) = row[3] else { throw ConformanceFailure("float: \(row[3])") }
            guard case .decimal(let dec) = row[4], dec.contains("12345.6") else {
                throw ConformanceFailure("numeric must stay verbatim-ish: \(row[4])")
            }
            guard case .text("xin chào") = row[5] else { throw ConformanceFailure("nvarchar: \(row[5])") }
            guard case .bytes(Data([0xDE, 0xAD, 0xBE, 0xEF])) = row[6] else {
                throw ConformanceFailure("varbinary: \(row[6])")
            }
            guard case .timestamp = row[7] else { throw ConformanceFailure("datetime: \(row[7])") }
            guard case .null = row[8] else { throw ConformanceFailure("null: \(row[8])") }
        }
    }

    @Test func streamsInBatches() async throws {
        try await harness.checkStreaming(
            setup: [],
            select: """
            WITH nums AS (
                SELECT 1 AS n
                UNION ALL
                SELECT n + 1 FROM nums WHERE n < 10000
            )
            SELECT n AS id, 'row-' + CAST(n AS NVARCHAR(10)) AS name FROM nums OPTION (MAXRECURSION 0)
            """,
            expectedRows: 10_000
        )
    }

    // No cancel test here (unlike Postgres/SQLite's own conformance suites):
    // capabilities.cancelQuery == false for this driver — see
    // SQLServerDriver.swift's capabilities comment for the real,
    // reproduced-via-testing reason (a secondary-connection KILL attempt
    // reliably deadlocked FreeTDS DB-Library, confirmed outside the test
    // suite too, not a flaky test artifact).

    @Test func errorClassification() async throws {
        try await harness.checkErrorClassification(
            badQuery: "SELECT * FROM berry_conf_table_does_not_exist_xyz",
            probeQuery: "SELECT 1"
        )
    }

    @Test func useDatabaseSwitchesOnTheSameConnection() async throws {
        let conn = try await harness.makeConnection() as! SQLServerConnection
        defer { Task { await conn.close() } }
        // master always exists — confirms setDatabase actually took effect
        // (SQL Server can USE without reconnecting, unlike Postgres).
        try await conn.setDatabase("master")
        let result = try await harness.drain(conn.execute("SELECT DB_NAME()"))
        guard case .text("master")? = result.rows.first?.first else {
            throw ConformanceFailure("Expected DB_NAME() == master after setDatabase, got \(String(describing: result.rows.first))")
        }
    }

    @Test func introspectorListsATableItJustCreated() async throws {
        let conn = try await harness.makeConnection() as! SQLServerConnection
        defer { Task { await conn.close() } }
        let name = "berry_conf_\(UUID().uuidString.prefix(8))"
        defer { Task { try? await harness.exec(conn, ["DROP TABLE IF EXISTS \(name)"]) } }

        try await harness.exec(conn, ["CREATE TABLE \(name) (id INT PRIMARY KEY, label NVARCHAR(50))"])
        let objects = try await conn.introspector.objects(in: "dbo")
        #expect(objects.contains { $0.name == name && $0.kind == .table })

        let detail = try await conn.introspector.tableDetail(TableRef(database: "dbo", name: name))
        #expect(detail.columns.map(\.name) == ["id", "label"])
        #expect(detail.columns.first?.isPrimaryKey == true)
    }
}
