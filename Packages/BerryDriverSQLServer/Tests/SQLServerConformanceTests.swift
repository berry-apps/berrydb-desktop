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
/// comment), and Swift Testing runs the tests of a suite concurrently by
/// default. A first run that way ended the test process without a summary or
/// a crash report. That is what DB-Library's default error handler does when a
/// login fails or a connection is lost, and it was the one in effect until the
/// driver installed its own after `dbinit()`; which login or connection it was
/// is not known. Running these tests concurrently has not been tried since.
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

    /// A `(max)` value is sent only up to `@@TEXTSIZE` bytes, and a session
    /// starts at 4096.
    @Test func theSessionAsksForWholeValues() async throws {
        let connection = try await harness.makeConnection()
        let read = try await run(connection.execute("""
            SELECT @@TEXTSIZE, REPLICATE(CAST('a' AS VARCHAR(MAX)), 100000), REPLICATE(CAST(N'a' AS NVARCHAR(MAX)), 100000)
            """))
        let row = try #require(read.rows.first)
        #expect(row[0] == .int(Int64(SQLServerTextSize.whole.bytes)))
        #expect(row[1].displayString?.count == 100_000)
        #expect(row[2].displayString?.count == 100_000)
        await connection.close()
    }

    /// `datetime` counts 1/300 s and the server prints it with three digits,
    /// .003 and .007 for one and two of them. A value read as 0.00333 s would
    /// be exported with digits `datetime` does not take back.
    @Test func datetimeIsReadInMilliseconds() async throws {
        let connection = try await harness.makeConnection()
        let times = ["00.000", "00.003", "00.007", "59.997"].map { "2024-03-10T23:30:\($0)" }
        let columns = times.map { "CAST('\($0)' AS DATETIME), CONVERT(VARCHAR(23), CAST('\($0)' AS DATETIME), 126)" }
        let read = try await run(connection.execute("SELECT " + columns.joined(separator: ", ")))
        let row = try #require(read.rows.first)
        for (index, time) in times.enumerated() {
            #expect(row[2 * index].displayString == time)
            #expect(row[2 * index + 1].displayString?.hasPrefix(time.prefix(19)) == true)
        }
        await connection.close()
    }

    /// The types with 100 ns, to the ends of their ranges. The offset puts
    /// the last ones on another day than UTC.
    @Test func timesAreReadWithEveryDigit() async throws {
        let connection = try await harness.makeConnection()
        let values: [(type: String, text: String)] = [
            ("DATE", "0001-01-01"), ("DATE", "1582-10-10"), ("DATE", "9999-12-31"), ("TIME(0)", "00:00:00"), ("TIME(3)", "09:05:07.12"),
            ("TIME(7)", "23:59:59.9999999"), ("DATETIME2(0)", "0001-01-01T00:00:00"), ("DATETIME2(7)", "9999-12-31T23:59:59.9999999"),
            ("DATETIME2(7)", "2024-02-29T10:00:00.0000001"), ("DATETIMEOFFSET(7)", "2024-03-01T00:30:00.5+07:00"),
            ("DATETIMEOFFSET(0)", "2023-12-31T23:30:00-03:30"), ("DATETIMEOFFSET(3)", "1899-12-31T00:00:00+00:00"),
            ("UNIQUEIDENTIFIER", "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"),
        ]
        let read = try await run(connection.execute("SELECT " + values.map { "CAST('\($0.text)' AS \($0.type))" }.joined(separator: ", ")))
        let row = try #require(read.rows.first)
        for (index, value) in values.enumerated() { #expect(row[index].displayString == value.text, "\(value.type)") }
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

    @Test func cancellation() async throws {
        try await harness.checkCancel(
            heavyQuery: "SELECT COUNT_BIG(*) FROM sys.all_columns a, sys.all_columns b, sys.all_columns c WHERE a.name + b.name = c.name",
            probeQuery: "SELECT 1"
        )
    }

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

    // MARK: - Plans

    /// Runs `body` on a connection of its own, closed before this returns.
    private func withConnection(_ body: (SQLServerConnection) async throws -> Void) async throws {
        let connection = try await SQLServerRepro.connect()
        var failure: (any Error)?
        do { try await body(connection) } catch { failure = error }
        await connection.close()
        if let failure { throw failure }
    }

    private func steps(_ statement: String) throws -> PlanSteps {
        try SQLServerDialect().planSteps(for: PlanRequest(statement: statement, kind: .estimated))
    }

    /// 42 when the session runs statements, a plan when it shows them.
    private func expectExecuting(_ connection: SQLServerConnection, after what: String) async throws {
        let answer = try await SQLServerRepro.run(connection, "SELECT 42 AS answer")
        #expect(answer.columns == ["answer"], "after \(what)")
        #expect(answer.rows == [[.int(42)]], "after \(what)")
    }

    @Test func planCaptureLeavesSessionExecuting() async throws {
        try await withConnection { connection in
            for statement in ["SELECT 1", "SELECT 1 -- one\nAS a -- two\nWHERE 1 = 1 -- three"] {
                let plan = try await connection.capturePlan(steps(statement), in: nil)
                #expect(plan.format == .sqlServerShowplanXML)
                #expect(plan.columns.count == 1)
                try await expectExecuting(connection, after: statement)
            }
            let missing = "SELECT * FROM berry_plan_missing_table"
            await #expect(throws: DriverError.self) {
                try await connection.capturePlan(steps(missing), in: nil)
            }
            try await expectExecuting(connection, after: missing)
        }
    }

    /// A `SET` the server refuses leaves the session running statements, so
    /// the DELETE would delete.
    @Test func planCaptureNeverExecutesWriteWhenSetupFails() async throws {
        try await withConnection { connection in
            _ = try await SQLServerRepro.run(connection, "CREATE TABLE #t (id INT); INSERT INTO #t VALUES (1), (2), (3)")
            let steps = PlanSteps(
                setup: ["SET SHOWPLAN_XML BOGUS"], plan: "DELETE FROM #t", cleanup: ["SET SHOWPLAN_XML OFF"],
                format: .sqlServerShowplanXML
            )
            await #expect(throws: PlanSetupFailed.self) { try await connection.capturePlan(steps, in: nil) }
            #expect(try await SQLServerRepro.run(connection, "SELECT COUNT(*) FROM #t").rows == [[.int(3)]])
            try await expectExecuting(connection, after: "a refused SET")
        }
    }

    /// Each of these acts when it is run.
    @Test func planningAWriteChangesNothing() async throws {
        try await withConnection { connection in
            let name = "berry_plan_\(UUID().uuidString.prefix(8))"
            _ = try await SQLServerRepro.run(connection, "CREATE TABLE \(name) (id INT)")
            _ = try await SQLServerRepro.run(connection, "INSERT INTO \(name) VALUES (1), (2), (3)")
            _ = try await SQLServerRepro.run(connection, "CREATE PROCEDURE \(name)_clear AS DELETE FROM \(name)")
            var failure: (any Error)?
            do {
                for statement in [
                    "INSERT INTO \(name) VALUES (4)",
                    "UPDATE \(name) SET id = 0",
                    "DELETE FROM \(name)",
                    "MERGE \(name) AS t USING (SELECT 1 AS id) AS s ON t.id = s.id WHEN MATCHED THEN DELETE;",
                    "SELECT * INTO \(name)_copy FROM \(name)",
                    "EXEC \(name)_clear",
                    "EXEC ('DELETE FROM \(name)')",
                ] {
                    _ = try await connection.capturePlan(steps(statement), in: nil)
                    let left = try await SQLServerRepro.run(
                        connection, "SELECT CAST(COUNT(*) AS INT), CAST(SUM(id) AS INT), OBJECT_ID('\(name)_copy') FROM \(name)"
                    )
                    #expect(left.rows == [[.int(3), .int(6), .null]], "\(statement)")
                }
            } catch {
                failure = error
            }
            for drop in ["PROCEDURE \(name)_clear", "TABLE \(name)", "TABLE \(name)_copy"] {
                let kind = drop.prefix { $0 != " " }
                _ = try? await SQLServerRepro.run(connection, "DROP \(kind) IF EXISTS \(drop.dropFirst(kind.count + 1))")
            }
            if let failure { throw failure }
        }
    }

    /// The plans are longer than the 4096 bytes at which a server cuts a long
    /// value by default
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-textsize-transact-sql),
    /// and the last one longer than 64 KB.
    @Test(arguments: [6, 60])
    func planXMLArrivesComplete(tables: Int) async throws {
        try await withConnection { connection in
            let joins = (1..<tables).map { "JOIN sys.objects o\($0) ON o\($0).object_id = o0.object_id" }
            let plan = try await connection.capturePlan(
                steps("SELECT o0.name FROM sys.objects o0 \(joins.joined(separator: " "))"), in: nil
            )
            guard case .text(let xml)? = plan.rows.first?.first else {
                throw ConformanceFailure("the plan is no text: \(plan.columns)")
            }
            #expect(xml.utf8.count > (tables == 6 ? 4096 : 65536), "\(xml.utf8.count) bytes")
            #expect(xml.hasPrefix("<ShowPlanXML"))
            #expect(XMLParser(data: Data(xml.utf8)).parse())
        }
    }

    /// Cancelled while it waits for its turn, a plan is not asked for.
    /// Cancelled later, it is finished, and the session is switched back.
    @Test func aCancelledPlanLeavesSessionExecuting() async throws {
        try await withConnection { connection in
            for delay in [0, 1, 5, 20] {
                let capture = Task { try await connection.capturePlan(steps("SELECT * FROM sys.objects"), in: nil) }
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                capture.cancel()
                _ = await capture.result
                try await expectExecuting(connection, after: "a cancel at \(delay) ms")
            }
        }
    }

    @Test func aFailedCleanupBreaksTheConnection() async throws {
        try await withConnection { connection in
            let steps = PlanSteps(
                setup: ["SET SHOWPLAN_XML ON"], plan: "SELECT 1", cleanup: ["SET SHOWPLAN_XML BOGUS"],
                format: .sqlServerShowplanXML
            )
            await #expect(throws: PlanCleanupFailed.self) { try await connection.capturePlan(steps, in: nil) }
            await #expect(throws: DriverError.self) { try await SQLServerRepro.run(connection, "SELECT 42 AS answer") }
        }
    }

    /// A plan is one long value, which a size the user set would cut.
    @Test func aPlanIsWholeAfterTheUserSetATextSize() async throws {
        try await withConnection { connection in
            _ = try await SQLServerRepro.run(connection, "SET TEXTSIZE 1000")
            let plan = try await connection.capturePlan(steps("SELECT * FROM sys.objects"), in: nil)
            #expect(try #require(plan.rows.first?.first?.displayString).count > 1000)
            await #expect(throws: DriverError.self) {
                try await connection.capturePlan(steps("SET TEXTSIZE 1000; SELECT * FROM berry_plan_missing_table"), in: nil)
            }
            let rows = try await SQLServerRepro.run(connection, "SELECT REPLICATE(CAST('a' AS VARCHAR(MAX)), 5000)").rows
            #expect(rows.first?.first?.displayString?.count == 5000)
        }
    }

    /// A user who can read the table and was not granted SHOWPLAN.
    @Test func aMissingPermissionIsNamed() async throws {
        try await withConnection { connection in
            let user = "berry_plan_\(UUID().uuidString.prefix(8))"
            let table = user + "_t"
            for sql in [
                "CREATE TABLE \(table) (id INT)", "CREATE USER \(user) WITHOUT LOGIN",
                "GRANT SELECT ON \(table) TO \(user)", "EXECUTE AS USER = '\(user)'",
            ] {
                _ = try await SQLServerRepro.run(connection, sql)
            }
            await #expect(throws: PlanPermissionMissing.self) {
                try await connection.capturePlan(steps("SELECT * FROM \(table)"), in: nil)
            }
            try await expectExecuting(connection, after: "a missing permission")
            _ = try await SQLServerRepro.run(connection, "REVERT")
            _ = try await SQLServerRepro.run(connection, "DROP TABLE \(table)")
            _ = try await SQLServerRepro.run(connection, "DROP USER \(user)")
        }
    }

    /// Who may not read the plans of the server gets the one for any value.
    @Test func withoutThePermissionThePlanLeavesOutTheValues() async throws {
        try await withConnection { connection in
            let user = "berry_plan_\(UUID().uuidString.prefix(8))"
            let table = user + "_t"
            for sql in [
                "CREATE TABLE \(table) (id INT)", "CREATE USER \(user) WITHOUT LOGIN",
                "GRANT SELECT ON \(table) TO \(user)", "GRANT SHOWPLAN TO \(user)", "EXECUTE AS USER = '\(user)'",
            ] {
                _ = try await SQLServerRepro.run(connection, sql)
            }
            var request = try steps("SELECT * FROM \(table) WHERE id = @id")
            request.binding = [TypedParameter(name: "@id", type: .integer, value: .int(7341))]
            let refused = try await connection.capturePlan(request, in: nil)
            #expect(refused.leavesOutValues && !"\(refused.rows)".contains("(7341)"))
            try await expectExecuting(connection, after: "a plan without the values")
            _ = try await SQLServerRepro.run(connection, "REVERT")
            let given = try await connection.capturePlan(request, in: nil)
            #expect(!given.leavesOutValues && "\(given.rows)".contains("(7341)"))
            try await expectExecuting(connection, after: "a plan for the values")
            _ = try await SQLServerRepro.run(connection, "DROP TABLE \(table)")
            _ = try await SQLServerRepro.run(connection, "DROP USER \(user)")
        }
    }

    // MARK: - Numbers of a table

    /// The numbers need no permission but the one to use the table, and a
    /// table that is hidden from the account has none, not 0.
    @Test(arguments: ["", ", INDEX store CLUSTERED COLUMNSTORE"])
    func theNumbersOfATableNeedNoFurtherPermission(index: String) async throws {
        try await withConnection { connection in
            let user = "berry_stats_\(UUID().uuidString.prefix(8))"
            let table = user + "_t", ref = TableRef(database: "dbo", name: table)
            for sql in [
                "CREATE TABLE dbo.\(table) (id INT\(index))", "INSERT INTO dbo.\(table) VALUES (1), (2)", "CREATE USER \(user) WITHOUT LOGIN",
            ] {
                _ = try await SQLServerRepro.run(connection, sql)
            }
            let own = try await connection.introspector.tableStats(ref)
            #expect(own.estimatedRowCount == 2)
            #expect(try #require(own.sizeBytes) > 0)
            #expect(own.rowEvidence == Evidence(count: .estimate, source: .statistics(.approximate)))

            _ = try await SQLServerRepro.run(connection, "EXECUTE AS USER = '\(user)'")
            let hidden = try await connection.introspector.tableStats(ref)
            #expect(hidden.estimatedRowCount == nil && hidden.sizeBytes == nil)
            _ = try await SQLServerRepro.run(connection, "REVERT")

            _ = try await SQLServerRepro.run(connection, "GRANT SELECT ON dbo.\(table) TO \(user)")
            _ = try await SQLServerRepro.run(connection, "EXECUTE AS USER = '\(user)'")
            let granted = try await connection.introspector.tableStats(ref)
            #expect(granted.estimatedRowCount == own.estimatedRowCount && granted.sizeBytes == own.sizeBytes)
            _ = try await SQLServerRepro.run(connection, "REVERT")
            _ = try await SQLServerRepro.run(connection, "DROP TABLE dbo.\(table)")
            _ = try await SQLServerRepro.run(connection, "DROP USER \(user)")
        }
    }
}
