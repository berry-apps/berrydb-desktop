import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// What `SessionStateTracker` holds after statements that ran on a real SQL
/// Server from `BERRYDB_TEST_SQLSERVER`, through `QueryService`: the server's
/// `@@TRANCOUNT` where the text and the transaction disagree, and the
/// documented behaviour the T-SQL reader relies on.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server session state", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerSessionStateTests {
    private typealias State = SessionStateTracker.State

    /// Runs `body` on a session of its own, with a table to write to that a
    /// second session creates and drops. The transaction `body` may leave
    /// open is rolled back first, or the drop would wait for its locks.
    private func withSession(_ body: (Session, _ table: String) async throws -> Void) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let server = try #require(TestServer.sqlServer)
        let config = ConnectionConfig(
            driver: .sqlserver, name: "session-state", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let observer = try await manager.open(config)
        let table = "berry_state_\(String(UUID().uuidString.prefix(8)).lowercased())"
        var failure: (any Error)?
        do {
            try await run("CREATE TABLE \(table) (id INT PRIMARY KEY)", on: observer)
            try await body(session, table)
        } catch {
            failure = error
        }
        try? await run("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION", on: session)
        try? await run("DROP TABLE IF EXISTS \(table)", on: observer)
        await manager.close(session.id)
        await manager.close(observer.id)
        SessionStateTracker.shared.forget(sessionID: session.id)
        SessionStateTracker.shared.forget(sessionID: observer.id)
        if let failure { throw failure }
    }

    private func run(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
    }

    private func state(_ session: Session) -> State {
        SessionStateTracker.shared.state(for: session.id)
    }

    /// The second INSERT repeats the primary key. Without XACT_ABORT that
    /// error ends its statement only and leaves the transaction open
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql).
    @Test func trancountIsReadAfterFailedBatch() async throws {
        try await withSession { session, table in
            await #expect(throws: DriverError.self) {
                try await run("BEGIN TRAN; INSERT INTO \(table) VALUES (1); INSERT INTO \(table) VALUES (1)", on: session)
            }
            #expect(state(session) == State(hasOpenTransaction: true))

            try await run("ROLLBACK", on: session)
            #expect(state(session) == State())
        }
    }

    @Test func xactAbortEndsTheTransactionThatTheTextDoesNotName() async throws {
        try await withSession { session, table in
            try await run("SET XACT_ABORT ON", on: session)
            try await run("BEGIN TRAN; INSERT INTO \(table) VALUES (1)", on: session)
            #expect(state(session) == State(hasOpenTransaction: true))

            await #expect(throws: DriverError.self) {
                try await run("INSERT INTO \(table) VALUES (1)", on: session)
            }
            #expect(state(session) == State())
        }
    }

    /// Were the second run not to open a transaction of its own, its row
    /// would be committed while the editor still offered Rollback.
    @Test func manualModeOpensANewTransactionAfterAnErrorEndedOne() async throws {
        try await withSession { session, table in
            let controller = await TransactionController()
            await controller.setAutoCommit(false, session: session)
            try await run("SET XACT_ABORT ON", on: session)

            #expect(await controller.beginIfNeeded(session: session))
            try await run("INSERT INTO \(table) VALUES (1)", on: session)
            await #expect(throws: DriverError.self) {
                try await run("INSERT INTO \(table) VALUES (1)", on: session)
            }
            #expect(state(session) == State())

            #expect(await controller.beginIfNeeded(session: session))
            #expect(state(session) == State(hasOpenTransaction: true))
            try await run("INSERT INTO \(table) VALUES (2)", on: session)
            #expect(await controller.rollback(session: session))
            #expect(state(session) == State())
            #expect(try await SQLServerAppTransaction.count("SELECT COUNT(*) FROM \(table)", on: session) == 0)
        }
    }

    @Test func innerCommitKeepsTheTransactionOpen() async throws {
        try await withSession { session, _ in
            try await run("BEGIN TRAN", on: session)
            try await run("BEGIN TRAN", on: session)
            try await run("COMMIT", on: session)
            #expect(state(session) == State(hasOpenTransaction: true))

            try await run("COMMIT", on: session)
            #expect(state(session) == State())
        }
    }

    @Test func rollbackToSavepointKeepsTheTransactionOpen() async throws {
        try await withSession { session, table in
            try await run("BEGIN TRANSACTION", on: session)
            try await run("SAVE TRANSACTION berry_apply_1", on: session)
            try await run("INSERT INTO \(table) VALUES (1)", on: session)
            try await run("ROLLBACK TRANSACTION berry_apply_1", on: session)
            #expect(state(session) == State(hasOpenTransaction: true))

            try await run("ROLLBACK TRANSACTION", on: session)
            #expect(state(session) == State())
        }
    }

    /// With the option on, an INSERT opens a transaction that turning the
    /// option off does not end.
    @Test func turningImplicitTransactionsOffLeavesTheTransactionOpen() async throws {
        try await withSession { session, table in
            try await run("SET IMPLICIT_TRANSACTIONS ON", on: session)
            #expect(state(session) == State(isAutocommitOff: true))

            try await run("INSERT INTO \(table) VALUES (1)", on: session)
            try await run("SET IMPLICIT_TRANSACTIONS OFF", on: session)
            #expect(state(session) == State(hasOpenTransaction: true))

            try await run("ROLLBACK", on: session)
            #expect(state(session) == State())
        }
    }

    /// Reading `@@TRANCOUNT` must not itself open the transaction that
    /// IMPLICIT_TRANSACTIONS opens for a SELECT from a table.
    @Test func readingTheCountOpensNoTransactionUnderANSIDefaults() async throws {
        try await withSession { session, _ in
            try await run("SET ANSI_DEFAULTS ON", on: session)
            #expect(state(session) == State(isAutocommitOff: true))
            try await run("SET ANSI_DEFAULTS OFF", on: session)
            #expect(state(session) == State())
        }
    }

    /// A TRY block that committed, and one whose CATCH rolled back, both end
    /// with no transaction, which the text alone cannot tell.
    @Test func tryCatchBatchEndsWithoutATransaction() async throws {
        try await withSession { session, table in
            for _ in 1...2 {
                try await run("""
                BEGIN TRY
                    BEGIN TRAN
                    INSERT INTO \(table) VALUES (1)
                    COMMIT
                END TRY
                BEGIN CATCH
                    IF @@TRANCOUNT > 0 ROLLBACK
                END CATCH
                """, on: session)
                #expect(state(session) == State())
            }
        }
    }

    /// The server raises error 266 for the changed count, so the call can
    /// fail while the transaction stays open. The procedure is temporary,
    /// which the session holds as well.
    @Test func procedureThatLeavesATransactionOpenIsSeen() async throws {
        try await withSession { session, _ in
            try await run("CREATE PROCEDURE #berry_open AS BEGIN TRANSACTION", on: session)
            #expect(state(session) == State(hasSessionLocalState: true))

            try? await run("EXEC #berry_open", on: session)
            #expect(state(session).hasOpenTransaction)
        }
    }

    @Test(arguments: [
        "CREATE TABLE #berry_state (id INT)",
        "CREATE TABLE [dbo].[#berry_state] (id INT)",
        "SELECT 1 AS id INTO #berry_state",
        "SET NOCOUNT ON\nDECLARE @id INT = 1\nSELECT @id AS id INTO #berry_state",
    ])
    func temporaryTableOutlivesItsBatch(_ sql: String) async throws {
        try await withSession { session, _ in
            try await run(sql, on: session)
            #expect(state(session) == State(hasSessionLocalState: true))
            try await run("SELECT * FROM #berry_state", on: session)
        }
    }
}
