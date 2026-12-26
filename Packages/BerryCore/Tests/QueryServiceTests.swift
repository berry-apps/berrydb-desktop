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
        QueryService.applyAutoLimitIfNeeded(sql, dialect: dialect, driver: nil, limit: limit)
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
/// session's own connection that can have changed it, failed runs included.
@Suite("QueryService and the server's transaction state")
struct QueryServiceServerTransactionStateTests {
    private func session(on connection: RecordedConnection, driver: DriverID = .libsql) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: driver, name: "recorded"),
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

        await connection.reportServerTransactionState(.open)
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
        await connection.reportServerTransactionState(.open)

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

    /// SQL Server answers with a round trip, which also resets the
    /// session's `@@ROWCOUNT`, so a statement that cannot have opened or
    /// ended a transaction asks nothing.
    @Test(arguments: [
        ("SELECT * FROM t", 0),
        ("INSERT INTO t VALUES ('commit tran')", 0),
        ("; WITH x AS (SELECT 1 AS a) SELECT a FROM x", 0),
        ("CREATE TABLE #t (id int)", 0),
        ("SAVE TRANSACTION s1", 0),
        ("SET TRANSACTION ISOLATION LEVEL SNAPSHOT", 0),
        ("BEGIN TRAN", 1),
        ("COMMIT", 1),
        ("rollback transaction", 1),
        ("ROLLBACK TRANSACTION s1", 1),
        ("SET IMPLICIT_TRANSACTIONS OFF", 1),
        ("SET ANSI_DEFAULTS OFF", 1),
        ("BEGIN SELECT 1 END", 1),
        ("EXEC dbo.transfer", 1),
        ("EXECUTE ('BEGIN TRAN')", 1),
        ("dbo.transfer 1, 2", 1),
        ("[dbo].[transfer]", 1),
    ])
    func sqlServerIsAskedOnlyAfterTextThatMayChangeATransaction(_ sql: String, _ reads: Int) async throws {
        let connection = RecordedConnection(replies: [.completes(sql)])
        let session = session(on: connection, driver: .sqlserver)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}

        #expect(connection.serverTransactionStateReads == reads)
    }

    /// The other reporter answers from memory, and is asked every time.
    @Test func libSQLIsAskedAfterEveryStatement() async throws {
        let connection = RecordedConnection(replies: [.completes("SELECT 1")])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        for try await _ in QueryService.execute("SELECT 1", on: session, autoLimit: nil, recordHistory: false) {}

        #expect(connection.serverTransactionStateReads == 1)
    }

    @Test func failedSQLServerBatchLeavingTransactionOpenIsTrackedAsOpen() async throws {
        let batch = "BEGIN TRAN; INSERT INTO t VALUES (1); INSERT INTO t VALUES (1)"
        let connection = RecordedConnection(replies: [
            .fails(batch, with: DriverError.queryFailed(message: "Violation of PRIMARY KEY constraint", code: 2627)),
        ])
        let session = session(on: connection, driver: .sqlserver)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await connection.reportServerTransactionState(.open)

        await #expect(throws: DriverError.self) {
            for try await _ in QueryService.execute(batch, on: session, recordHistory: false) {}
        }

        #expect(SessionStateTracker.shared.state(for: session.id) == SessionStateTracker.State(hasOpenTransaction: true))
    }

    /// Under XACT_ABORT a failed INSERT rolls the whole transaction back
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql),
    /// and its text says nothing about a transaction.
    @Test func failedSQLServerStatementThatEndedTheTransactionIsTrackedAsEnded() async throws {
        let insert = "INSERT INTO t VALUES (1)"
        let connection = RecordedConnection(replies: [
            .completes("BEGIN TRAN"),
            .fails(insert, with: DriverError.queryFailed(message: "Violation of PRIMARY KEY constraint", code: 2627)),
        ])
        let session = session(on: connection, driver: .sqlserver)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await connection.reportServerTransactionState(.open)
        for try await _ in QueryService.execute("BEGIN TRAN", on: session, recordHistory: false) {}
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)

        await connection.reportServerTransactionState(.none)
        await #expect(throws: DriverError.self) {
            for try await _ in QueryService.execute(insert, on: session, recordHistory: false) {}
        }

        #expect(SessionStateTracker.shared.state(for: session.id) == SessionStateTracker.State())
    }

    /// COMMIT of an inner transaction only lowers `@@TRANCOUNT`.
    @Test func innerCommitOnSQLServerKeepsTheTransactionTheServerReports() async throws {
        let connection = RecordedConnection(replies: [.completes("BEGIN TRAN"), .completes("COMMIT")])
        let session = session(on: connection, driver: .sqlserver)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await connection.reportServerTransactionState(.open)

        for sql in ["BEGIN TRAN", "BEGIN TRAN", "COMMIT"] {
            for try await _ in QueryService.execute(sql, on: session, recordHistory: false) {}
        }
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)

        await connection.reportServerTransactionState(.none)
        for try await _ in QueryService.execute("COMMIT", on: session, recordHistory: false) {}
        #expect(SessionStateTracker.shared.state(for: session.id) == SessionStateTracker.State())
    }
}

/// QueryService asks the gate for every statement an authorization does
/// not cover. The production sessions here have no prompter of their own,
/// so a statement that reaches the gate is refused: a refusal proves the
/// gate was asked, a run proves it was not. Prompters other suites install
/// treat these sessions as they would with no prompter at all.
@Suite("QueryService authorization")
struct QueryServiceAuthorizationTests {
    private func productionSession(on connection: RecordedConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: true,
            config: ConnectionConfig(driver: .postgres, name: "recorded", database: "appdb"),
            connection: connection,
            capabilities: Capabilities(), dialect: TestSQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    private func run(_ sql: String, on session: Session, autoLimit: Int? = nil, authorization: WriteAuthorization? = nil) async throws {
        for try await _ in QueryService.execute(
            sql, on: session, autoLimit: autoLimit, recordHistory: false, authorization: authorization
        ) {}
    }

    @Test func statementOutsideAuthorizationStillPrompts() async throws {
        let approved = "UPDATE t SET a = 1 WHERE id = 1"
        let connection = RecordedConnection(replies: [.completes(approved)])
        let session = productionSession(on: connection)
        let authorization = try #require(await QueryService.authorize(
            [approved], on: session, presenter: RecordingPrompter(.typeExpectedName)
        ))

        try await run(approved, on: session, authorization: authorization)
        await #expect(throws: DriverError.self) {
            try await run("DELETE FROM t WHERE id = 2", on: session, authorization: authorization)
        }
        // A second run of the approved statement was not part of the approval.
        await #expect(throws: DriverError.self) {
            try await run(approved, on: session, authorization: authorization)
        }
        #expect(connection.statements == [approved])
    }

    @Test func authorizedStatementSkipsPrompt() async throws {
        let statements = ["DELETE FROM t WHERE id = 1", "DROP TABLE u"]
        let connection = RecordedConnection(replies: statements.map { .completes($0) })
        let session = productionSession(on: connection)
        let prompter = RecordingPrompter(.typeExpectedName)
        let authorization = try #require(await QueryService.authorize(statements, on: session, presenter: prompter))

        for statement in statements {
            try await run(statement, on: session, authorization: authorization)
        }

        #expect(prompter.prompts.count == 1)
        #expect(connection.statements == statements)
    }

    @Test func coversComparesPreAutoLimitText() async throws {
        let locking = "SELECT * FROM t FOR UPDATE"
        let connection = RecordedConnection(replies: [.completes("SELECT * FROM t FOR UPDATE LIMIT 1000")])
        let session = productionSession(on: connection)
        let authorization = try #require(await QueryService.authorize(
            [locking], on: session, presenter: RecordingPrompter(.typeExpectedName)
        ))

        try await run(locking, on: session, autoLimit: 1000, authorization: authorization)

        #expect(connection.statements == ["SELECT * FROM t FOR UPDATE LIMIT 1000"])
    }

    @Test func deniedStatementNeverReachesTheConnection() async throws {
        let connection = RecordedConnection(replies: [.completes("SELECT 1")])
        let session = productionSession(on: connection)

        await #expect(throws: DriverError.self) {
            try await run("DELETE FROM t", on: session)
        }
        try await run("SELECT 1", on: session)
        #expect(connection.statements == ["SELECT 1"])
    }
}

/// What leaves `QueryService` for history and for a prompt never holds the
/// password a statement sets, while the connection receives it.
@Suite("QueryService passwords")
struct QueryServicePasswordTests {
    private func session(
        on connection: RecordedConnection, driver: DriverID = .mysql, isProduction: Bool = false
    ) -> Session {
        Session(
            id: UUID(), profileID: UUID(), isProduction: isProduction,
            config: ConnectionConfig(driver: driver, name: "recorded", database: "appdb"),
            connection: connection,
            capabilities: Capabilities(), dialect: TestSQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: true
        )
    }

    private let create = "CREATE USER `app`@`%` IDENTIFIED BY 'hunter2'"

    @Test func historyReceivesRedactedSQL() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [])
        let session = session(on: connection)
        let recorded = try await RecordedHistory.statements(of: session) {
            for try await _ in QueryService.execute(create, on: session, autoLimit: nil) {}
        }
        #expect(recorded.map(\.sql) == ["CREATE USER `app`@`%` IDENTIFIED BY '\(SQLSecretRedactor.mask)'"])
        #expect(connection.statements.contains(create))
    }

    @Test func aWriteWithoutAnAnswerIsNotCalledFailed() async throws {
        let (lost, refused) = ("UPDATE t SET a = a + 1", "UPDATE t SET b = 1")
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails(lost, with: DriverError.writeOutcomeUnknown), .fails(refused),
        ])
        let session = session(on: connection)
        let recorded = try await RecordedHistory.statements(of: session) {
            for sql in [lost, refused] {
                await #expect(throws: DriverError.self) {
                    for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
                }
            }
        }
        #expect(recorded.map(\.status) == [.unconfirmed, .failed])
        #expect(recorded.allSatisfy { $0.transaction == nil }, "the end of a later transaction must not settle it")
        #expect(recorded.first?.errorMessage == DriverError.writeOutcomeUnknown.localizedDescription)
    }

    @Test func historyErrorMessageIsRedacted() async throws {
        let failing = "CREATE USER app IDENTIFIED 'hunter2'"
        var fields = ServerErrorFields()
        fields.detail = "Failing row contains (7, ann@example.com)."
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails(failing, with: DriverError.queryFailed(
                message: "syntax to use near ''hunter2'' at line 1", code: 1064, fields: fields
            )),
        ])
        let session = session(on: connection)
        let recorded = try await RecordedHistory.statements(of: session) {
            await #expect(throws: DriverError.self) {
                for try await _ in QueryService.execute(failing, on: session, autoLimit: nil) {}
            }
        }
        let entry = try #require(recorded.first)
        #expect(entry.status == .failed)
        #expect(!entry.sql.contains("hunter2"))
        let message = try #require(entry.errorMessage)
        #expect(message.contains("(1064): syntax to use near"))
        #expect(!message.contains("hunter2"))
        // Nor a row of the user's, which the server names in the detail.
        #expect(!message.contains("example.com"))
    }

    /// A literal behind SQL Server's `N` prefix and one inside a DO block
    /// are passwords too.
    @Test func prompterReceivesRedactedSQL() async throws {
        let statements: [(String, DriverID)] = [
            (create, .mysql),
            ("CREATE LOGIN [app] WITH PASSWORD = N'hunter2'", .sqlserver),
            ("DO $$ BEGIN CREATE ROLE app PASSWORD 'hunter2'; END $$", .postgres),
        ]
        for (sql, driver) in statements {
            let session = session(on: RecordedConnection(replies: []), driver: driver, isProduction: true)
            let prompter = RecordingPrompter(.typeExpectedName)
            _ = await QueryService.authorize([sql], on: session, presenter: prompter)
            let shown = prompter.prompts.flatMap(\.operations).map(\.display)
            #expect(!shown.isEmpty)
            #expect(shown.allSatisfy { !$0.contains("hunter2") }, "\(shown)")
        }
    }

    /// Run again from history, the statement would set the mask itself as
    /// the password.
    @Test func aMaskedStatementIsNotSent() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [])
        let session = session(on: connection)
        let masked = SQLSecretRedactor.redact(create, driver: .mysql)
        do {
            for try await _ in QueryService.execute(masked, on: session, autoLimit: nil) {}
            Issue.record("the statement ran")
        } catch DriverError.passwordMasked {}
        #expect(connection.statements.isEmpty)
    }
}
