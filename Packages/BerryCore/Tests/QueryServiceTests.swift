import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Auto-LIMIT
@Suite("QueryService auto-LIMIT")
struct QueryServiceAutoLimitTests {
    private let dialect = TestSQLDialect()

    private func apply(_ sql: String, limit: Int? = 1000) -> String {
        QueryService.applyAutoLimitIfNeeded(sql, dialect: dialect, limit: limit)
    }

    @Test func appendsLimitToBareSelect() {
        #expect(apply("SELECT * FROM users") == "SELECT * FROM users LIMIT 1000")
    }

    @Test func keepsTrailingSemicolon() {
        #expect(apply("SELECT * FROM users;") == "SELECT * FROM users LIMIT 1000;")
    }

    @Test func respectsExistingLimit() {
        let sql = "SELECT * FROM users LIMIT 5"
        #expect(apply(sql) == sql)
    }

    @Test func detectsLimitCaseInsensitively() {
        let sql = "select * from users limit 5"
        #expect(apply(sql) == sql)
    }

    @Test func appliesToWithQueries() {
        #expect(
            apply("WITH x AS (SELECT 1) SELECT * FROM x")
                == "WITH x AS (SELECT 1) SELECT * FROM x LIMIT 1000"
        )
    }

    @Test func skipsNonSelect() {
        let update = "UPDATE users SET name = 'a'"
        #expect(apply(update) == update)
        let ddl = "CREATE TABLE t (x INTEGER)"
        #expect(apply(ddl) == ddl)
    }

    @Test func skipsMultiStatementScripts() {
        let script = "SELECT 1; SELECT 2"
        #expect(apply(script) == script)
    }

    @Test func skipsWhenDisabled() {
        #expect(apply("SELECT * FROM users", limit: nil) == "SELECT * FROM users")
    }
}

/// A connection that reports the server's transaction state corrects what
/// the statements' keywords told the tracker, after every run on the
/// session's own connection, failed runs included.
@Suite("QueryService and the server's transaction state")
struct QueryServiceServerTransactionStateTests {
    private func session(on connection: RecordedConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .libsql, name: "recorded"),
            connection: connection,
            capabilities: Capabilities(), dialect: TestSQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    @Test func failedScriptLeavingTransactionOpenIsTrackedAsOpen() async throws {
        let script = "BEGIN; INSERT INTO t VALUES (1); INSERT INTO missing VALUES (1)"
        let connection = RecordedConnection(replies: [
            .fails(script, with: DriverError.queryFailed(message: "no such table: missing", code: nil)),
            .completes("ROLLBACK"),
        ])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await connection.reportServerTransactionState(.open(depth: nil))
        await #expect(throws: DriverError.self) {
            for try await _ in QueryService.execute(script, on: session, recordHistory: false) {}
        }
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)

        await connection.reportServerTransactionState(.none)
        for try await _ in QueryService.execute("ROLLBACK", on: session, recordHistory: false) {}
        #expect(SessionStateTracker.shared.state(for: session.id) == SessionStateTracker.State())
    }

    @Test func sideConnectionRunDoesNotQueryServerState() async throws {
        let connection = RecordedConnection(replies: [.completes("BEGIN")])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await connection.reportServerTransactionState(.open(depth: nil))

        let elsewhere: QueryService.StatementRunner = { _ in
            AsyncThrowingStream { continuation in
                continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                continuation.finish()
            }
        }
        for try await _ in QueryService.execute("BEGIN", on: session, recordHistory: false, via: elsewhere) {}

        #expect(connection.serverTransactionStateReads == 0)
        #expect(!SessionStateTracker.shared.isTracking(sessionID: session.id))
    }
}
