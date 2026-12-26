import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Runs against a real SQL Server from `BERRYDB_TEST_SQLSERVER`; skipped when
/// the variable is unset. Serialized because FreeTDS DB-Library's message
/// handlers are process-global, as the conformance suite explains.
///
/// `run` suspends between 500-row batches. These tests start a second call
/// on the same connection while a long result is still streaming, which is
/// when DB-Library would see a new command with rows of the current one
/// unread.
@Suite("SQL Server connection turn", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerConnectionTurnTests {
    private func openConnection() async throws -> SQLServerConnection {
        let server = TestServer.sqlServer!
        return try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver,
            name: "turn",
            host: server.host,
            port: server.port,
            username: server.username,
            password: server.password,
            database: server.database
        ))
    }

    /// The integers `offset ..< offset + 10^digits` in one column, built from
    /// a cross join of digits so the row count does not depend on the
    /// server's catalog. 100,000 rows are 200 batches, so `run` yields far
    /// more often than the test needs.
    private static func numbers(digits: Int, offset: Int = 0) -> String {
        let aliases = (0..<digits).map { "d\($0)" }
        let terms = aliases.enumerated().map { index, alias in
            "\(alias).v * \(Int(pow(10, Double(index))))"
        }
        let sources = aliases.map { "digits AS \($0)" }
        return """
        WITH digits AS (SELECT v FROM (VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) AS t(v))
        SELECT \(offset) + \(terms.joined(separator: " + ")) AS n
        FROM \(sources.joined(separator: " CROSS JOIN "))
        """
    }

    private static func expected(digits: Int, offset: Int = 0) -> Set<BerryValue> {
        let count = Int(pow(10, Double(digits)))
        return Set((offset..<(offset + count)).map { BerryValue.int(Int64($0)) })
    }

    /// The first column of every row, after running `onFirstBatch` when the
    /// first batch arrives.
    private func firstColumn(
        of stream: AsyncThrowingStream<ResultEvent, Error>,
        onFirstBatch: () async -> Void = {}
    ) async throws -> [BerryValue] {
        var values: [BerryValue] = []
        var sawBatch = false
        for try await event in stream {
            guard case .rows(let batch) = event else { continue }
            values.append(contentsOf: batch.compactMap(\.first))
            if !sawBatch {
                sawBatch = true
                await onFirstBatch()
            }
        }
        return values
    }

    private static func isNotConnected(_ error: (any Error)?) -> Bool {
        guard case .notConnected? = error as? DriverError else { return false }
        return true
    }

    @Test func queryAllWaitsForStreamingRun() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        var probe: Task<[[BerryValue]], Error>?
        let values = try await firstColumn(of: connection.execute(Self.numbers(digits: 5))) {
            probe = Task { try await connection.queryAll("SELECT 42") }
        }

        #expect(values.count == 100_000)
        #expect(Set(values) == Self.expected(digits: 5))
        let probed = try await probe?.value
        #expect(probed == [[.int(42)]])
    }

    @Test func twoConcurrentRunsDoNotInterleave() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        async let first = firstColumn(of: connection.execute(Self.numbers(digits: 5)))
        async let second = firstColumn(of: connection.execute(Self.numbers(digits: 5, offset: 1_000_000)))
        let (firstValues, secondValues) = try await (first, second)

        #expect(firstValues.count == 100_000)
        #expect(Set(firstValues) == Self.expected(digits: 5))
        #expect(secondValues.count == 100_000)
        #expect(Set(secondValues) == Self.expected(digits: 5, offset: 1_000_000))
    }

    @Test func pingWaitsForStreamingRun() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        var probe: Task<Bool, Never>?
        let values = try await firstColumn(of: connection.execute(Self.numbers(digits: 5))) {
            probe = Task { await connection.ping() }
        }

        #expect(values.count == 100_000)
        let alive = await probe?.value
        #expect(alive == true)
    }

    /// Statements that fail after sending their column metadata, as SQL
    /// Server 2022 does for a value that cannot be converted. FreeTDS 1.6.5
    /// then reports the statement as complete. The rows sent before the error
    /// arrive, the error follows them, and the connection stays usable.
    @Test(arguments: [
        ("SELECT CONVERT(int, v) AS n FROM (VALUES ('x'), ('1')) AS t(v); SELECT 2", []),
        ("SELECT CONVERT(int, v) AS n FROM (VALUES ('1'), ('x')) AS t(v)", [BerryValue.int(1)]),
        ("SELECT CONVERT(int, v) AS n FROM (VALUES ('1'), ('x')) AS t(v); SELECT 2", [BerryValue.int(1)]),
    ])
    func anErrorAfterTheColumnsIsReported(batch: String, sent: [BerryValue]) async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        var columns: [[String]] = []
        var values: [BerryValue] = []
        var failure: (any Error)?
        do {
            for try await event in connection.execute(batch) {
                if case .columns(let metas) = event { columns.append(metas.map(\.name)) }
                if case .rows(let rows) = event { values += rows.compactMap(\.first) }
            }
        } catch {
            failure = error
        }
        #expect(columns == [["n"]])
        #expect(values == sent)
        #expect(failure?.localizedDescription.contains("Conversion failed") == true, "\(String(describing: failure))")

        let after = try await firstColumn(of: connection.execute("SELECT 42"))
        #expect(after == [.int(42)])
    }

    /// The catalog reads go through `queryAll`, where a short result would
    /// look like a table or a schema that is gone.
    @Test func queryAllReportsAnErrorAfterTheFirstRows() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        await #expect(throws: DriverError.self) {
            _ = try await connection.queryAll("SELECT CONVERT(int, v) AS n FROM (VALUES ('1'), ('x')) AS t(v)")
        }
        #expect(try await connection.queryAll("SELECT 43") == [[.int(43)]])
        #expect(await connection.ping())
    }

    /// A procedure can raise an error above severity 10 and carry on. The
    /// call fails with that error, after the rows sent before it.
    @Test(arguments: [
        ("EXEC sp_executesql N'RAISERROR(''raised'', 16, 1); SELECT 1 AS n'", [BerryValue.int(1)]),
        ("EXEC sp_executesql N'SELECT 1 AS n; RAISERROR(''raised'', 16, 1); SELECT 2 AS n'", [BerryValue.int(1)]),
        ("EXEC sp_executesql N'SELECT 1 AS n; RAISERROR(''raised'', 16, 1)'", [BerryValue.int(1)]),
    ])
    func aProcedureThatRaisesAnErrorAndCarriesOnFails(batch: String, sent: [BerryValue]) async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        var values: [BerryValue] = []
        var failure: (any Error)?
        do {
            for try await event in connection.execute(batch) {
                if case .rows(let rows) = event { values += rows.compactMap(\.first) }
            }
        } catch {
            failure = error
        }
        #expect(values == sent)
        #expect(failure?.localizedDescription.contains("raised") == true, "\(String(describing: failure))")
        #expect(try await connection.queryAll("SELECT 43") == [[.int(43)]])
    }

    /// The server keeps an error that a CATCH block handles to itself, also
    /// when the failed statement had sent its columns.
    @Test func anErrorCaughtOnTheServerDoesNotFailTheBatch() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        let batch = """
        BEGIN TRY SELECT CONVERT(int, v) AS n FROM (VALUES ('1'), ('x')) AS t(v) END TRY
        BEGIN CATCH SELECT 2 AS n END CATCH
        """
        #expect(try await firstColumn(of: connection.execute(batch)) == [.int(1), .int(2)])
    }

    /// Messages of severity 10 and below are not errors
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-error-severities).
    /// So is the warning that an aggregate left NULL out, and a division by
    /// zero once the user has turned its error off
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-arithabort-transact-sql).
    @Test(arguments: [
        ("ON", "SELECT 1 AS n; RAISERROR('a notice', 9, 1)", BerryValue.int(1)),
        ("ON", "SELECT SUM(v) AS n FROM (VALUES (1), (NULL)) AS t(v)", BerryValue.int(1)),
        ("OFF", "SELECT 1/0 AS n", BerryValue.null),
        ("OFF", "SELECT CONVERT(tinyint, 300) AS n", BerryValue.null),
    ])
    func aNoticeDoesNotFailAStatement(warnings: String, batch: String, value: BerryValue) async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }
        _ = try await firstColumn(of: connection.execute("SET ANSI_WARNINGS, ARITHABORT \(warnings)"))

        #expect(try await firstColumn(of: connection.execute(batch)) == [value])
        #expect(try await firstColumn(of: connection.execute("RAISERROR('a notice', 9, 1); \(batch)")) == [value])
        #expect(try await connection.queryAll(batch) == [[value]])
    }

    /// The server skips the row and only says so. It goes through `execute`
    /// alone, because `queryAll` returns the batch's first result, which has
    /// no columns here.
    @Test func anIgnoredDuplicateKeyDoesNotFailTheInsert() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        let batch = """
        SET NOCOUNT ON; DECLARE @t TABLE (n int PRIMARY KEY WITH (IGNORE_DUP_KEY = ON));
        INSERT @t VALUES (1), (1); SELECT n FROM @t
        """
        #expect(try await firstColumn(of: connection.execute(batch)) == [.int(1)])
    }

    /// Batches whose failing statement sends no column metadata first, so
    /// `dbsqlexec` or `dbresults` reports the failure, including several
    /// failures in a row, which the drain must read through on a healthy
    /// connection rather than give the connection up.
    @Test(arguments: [
        "RAISERROR('turn test', 16, 1); SELECT 2",
        "SELECT 1; RAISERROR('turn test', 16, 1); SELECT 2",
        "RAISERROR('turn test', 16, 1); RAISERROR('turn test', 16, 1); RAISERROR('turn test', 16, 1); SELECT 2",
    ])
    func raisedErrorInBatchLeavesConnectionUsable(batch: String) async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        await #expect(throws: DriverError.self) {
            _ = try await firstColumn(of: connection.execute(batch))
        }

        let after = try await firstColumn(of: connection.execute("SELECT 42"))
        #expect(after == [.int(42)])
        #expect(try await connection.queryAll("SELECT 43") == [[.int(43)]])
        #expect(await connection.ping())
    }

    @Test func closeDuringStreamingRunDoesNotCrash() async throws {
        let connection = try await openConnection()

        var thrown: (any Error)?
        do {
            _ = try await firstColumn(of: connection.execute(Self.numbers(digits: 6))) {
                await connection.close()
            }
        } catch {
            thrown = error
        }

        #expect(Self.isNotConnected(thrown), "stream ended with \(String(describing: thrown))")
        #expect(await connection.ping() == false)
    }

    @Test func queryAllWaitingBehindClosingRunReturnsNotConnected() async throws {
        let connection = try await openConnection()

        var waiting: Task<[[BerryValue]], Error>?
        var thrown: (any Error)?
        do {
            _ = try await firstColumn(of: connection.execute(Self.numbers(digits: 6))) {
                waiting = Task { try await connection.queryAll("SELECT 42") }
                // Gives the waiting call time to queue for the turn behind
                // the streaming run before the close.
                try? await Task.sleep(for: .milliseconds(20))
                await connection.close()
            }
        } catch {
            thrown = error
        }

        #expect(Self.isNotConnected(thrown), "stream ended with \(String(describing: thrown))")
        let result = await waiting?.result
        guard case .failure(let error)? = result else {
            Issue.record("queryAll behind a closing run returned \(String(describing: result))")
            return
        }
        #expect(Self.isNotConnected(error), "queryAll failed with \(error)")
    }

    @Test func serverTransactionStateFollowsTrancount() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        #expect(await connection.serverTransactionState() == ServerTransactionState.none)
        _ = try await firstColumn(of: connection.execute("BEGIN TRANSACTION"))
        #expect(await connection.serverTransactionState() == .open)
        _ = try await firstColumn(of: connection.execute("BEGIN TRANSACTION; COMMIT"))
        #expect(await connection.serverTransactionState() == .open)
        _ = try await firstColumn(of: connection.execute("ROLLBACK"))
        #expect(await connection.serverTransactionState() == ServerTransactionState.none)
    }

    @Test func serverTransactionStateWaitsForStreamingRun() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }

        var probe: Task<ServerTransactionState, Never>?
        let values = try await firstColumn(of: connection.execute(Self.numbers(digits: 5))) {
            probe = Task { await connection.serverTransactionState() }
        }

        #expect(values.count == 100_000)
        #expect(await probe?.value == ServerTransactionState.none)
    }

    /// With these options on, the server returns a plan, no rows or nothing
    /// for `SELECT @@TRANCOUNT`. The state must not read as "no transaction"
    /// then, and the connection must stay usable.
    @Test(arguments: ["SHOWPLAN_XML", "SHOWPLAN_ALL", "SHOWPLAN_TEXT", "NOEXEC", "PARSEONLY", "FMTONLY"])
    func serverTransactionStateIsUnknownWhileStatementsDoNotRun(option: String) async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }
        _ = try await firstColumn(of: connection.execute("BEGIN TRANSACTION"))

        _ = try await firstColumn(of: connection.execute("SET \(option) ON"))
        #expect(await connection.serverTransactionState() == .unknown)

        _ = try await firstColumn(of: connection.execute("SET \(option) OFF"))
        #expect(await connection.serverTransactionState() == .open)
        _ = try await firstColumn(of: connection.execute("ROLLBACK"))
        #expect(await connection.serverTransactionState() == ServerTransactionState.none)
    }

    @Test func serverTransactionStateOfClosedConnectionIsUnknown() async throws {
        let connection = try await openConnection()
        await connection.close()
        #expect(await connection.serverTransactionState() == .unknown)
    }
}
