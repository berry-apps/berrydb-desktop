import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

/// What a failed statement does to an open transaction on a real PostgreSQL
/// server from `BERRYDB_TEST_POSTGRES`. The SQL is fixed text sent straight
/// to the driver, the shape a failed plan probe takes inside a transaction
/// the user opened. This behaviour is why the Query Analyzer sends no plan
/// probe while the session holds a transaction.
@Suite("Postgres aborted transaction reproduction", .serialized, .enabled(if: TestServer.postgres != nil))
struct PostgresAbortedTransactionReproductionTests {
    /// After an error, PostgreSQL rejects every later statement of the
    /// transaction with SQLSTATE 25P02 `in_failed_sql_transaction`
    /// (https://www.postgresql.org/docs/current/errcodes-appendix.html) until
    /// the transaction block ends, and a `COMMIT` of an aborted transaction
    /// rolls it back (https://www.postgresql.org/docs/current/sql-commit.html).
    /// The server gives no error for that COMMIT, so the driver has to.
    /// Expected: `SELECT 1` fails, `COMMIT` fails with `commitRolledBack`,
    /// and after it the table holds no row.
    /// The driver keeps the server's message, not its SQLSTATE, so the test
    /// matches the message PostgreSQL is expected to give for 25P02, "current
    /// transaction is aborted, commands ignored until end of transaction
    /// block", and the log shows the message as received.
    @Test func failedStatementAbortsOpenTransaction() async throws {
        let server = try #require(TestServer.postgres)
        let connection = try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres,
            name: "repro",
            host: server.host,
            port: server.port,
            username: server.username,
            password: server.password,
            database: server.database
        ))
        let table = "berry_repro_\(UUID().uuidString.prefix(8).lowercased())"
        var failure: (any Error)?
        do {
            try await exec(connection, "CREATE TABLE \(table) (id int)")
            let version = try await rows(connection, "SELECT version()")
            print("PostgresAbortedTransactionReproductionTests server: \(version)")
            try await exec(connection, "BEGIN")
            try await exec(connection, "INSERT INTO \(table) VALUES (1)")

            var explainError: (any Error)?
            do {
                try await exec(connection, "EXPLAIN SELECT * FROM berry_missing_table")
            } catch {
                explainError = error
            }
            var selectError: (any Error)?
            do {
                try await exec(connection, "SELECT 1")
            } catch {
                selectError = error
            }
            var commitError: (any Error)?
            do {
                try await exec(connection, "COMMIT")
            } catch {
                commitError = error
            }
            let count = try await rows(connection, "SELECT count(*) FROM \(table)")
            print("PostgresAbortedTransactionReproductionTests: EXPLAIN error \(explainError.map { "\($0)" } ?? "none")")
            print("PostgresAbortedTransactionReproductionTests: SELECT 1 error \(selectError.map { "\($0)" } ?? "none")")
            print("PostgresAbortedTransactionReproductionTests: COMMIT error \(commitError.map { "\($0)" } ?? "none"), rows after COMMIT \(count)")
            #expect(explainError != nil)
            #expect(selectError.map { "\($0)".contains("current transaction is aborted") } == true)
            #expect(commitError.map { if case DriverError.commitRolledBack = $0 { true } else { false } } == true)
            #expect(count == [[.int(0)]])
        } catch {
            failure = error
        }
        _ = try? await exec(connection, "ROLLBACK")
        _ = try? await exec(connection, "DROP TABLE IF EXISTS \(table)")
        await connection.close()
        if let failure { throw failure }
    }

    private func exec(_ connection: PostgresDriverConnection, _ sql: String) async throws {
        for try await _ in connection.execute(sql) {}
    }

    private func rows(_ connection: PostgresDriverConnection, _ sql: String) async throws -> [[BerryValue]] {
        var result: [[BerryValue]] = []
        for try await event in connection.execute(sql) {
            if case .rows(let batch) = event { result += batch }
        }
        return result
    }
}
