import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The statements a `TransactionScope` sends on each engine and what it
/// reports, on a recorded connection. The servers' side of the same rules is
/// checked by `PostgresScriptImportTests`, `MySQLTransactionScopeTests` and
/// `SQLServerChangeSetTests`.
@Suite("Transaction scope")
struct TransactionScopeTests {
    private static let refused = DriverError.queryFailed(message: "refused", code: nil)
    private static let noSavepoint = DriverError.queryFailed(
        message: "SAVEPOINT berrydb_stmt does not exist", code: nil
    )

    private func session(
        _ driver: DriverID, _ dialect: any SQLDialect, on connection: RecordedConnection, transactions: Bool = true
    ) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: transactions), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    /// A body that gives the scope `statements` one by one and commits.
    private func runAll(
        _ statements: [String], on session: Session, options: TransactionScope.Options
    ) async throws -> TransactionScope.Outcome<Int> {
        try await TransactionScope.run(on: session, options: options) { runner in
            for (offset, sql) in statements.enumerated() { try await runner.run(sql, line: offset + 1) }
            return (statements.count, .commit)
        }
    }

    // MARK: Ending

    @Test func commitsWhatTheBodyRan() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(["INSERT 1", "INSERT 2"], on: session, options: .init())

        #expect(connection.statements == ["BEGIN", "INSERT 1", "INSERT 2", "COMMIT"])
        #expect(outcome.isAtomic)
        #expect(outcome.succeeded == 2)
        #expect(outcome.kept == 2)
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    @Test func rollsBackWhenTheBodyAsksTo() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await TransactionScope.run(on: session) { runner in
            try await runner.run("INSERT 1")
            return ("done", .rollback)
        }

        #expect(connection.statements == ["BEGIN", "INSERT 1", "ROLLBACK"])
        #expect(outcome.value == "done")
        #expect(outcome.succeeded == 1)
        #expect(outcome.kept == 0)
    }

    @Test func rollsBackAndRethrowsWhatTheBodyThrows() async throws {
        struct Unreadable: Error {}
        let connection = RecordedConnection(matching: .contains)
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: Unreadable.self) {
            try await TransactionScope.run(on: session) { runner -> (Int, TransactionScope.End) in
                try await runner.run("INSERT 1")
                throw Unreadable()
            }
        }

        #expect(connection.statements == ["BEGIN", "INSERT 1", "ROLLBACK"])
    }

    /// A refused COMMIT can leave the transaction open, as SQLite's does when
    /// a deferred foreign key fails.
    @Test func rollsBackWhenCommitFails() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("COMMIT", with: Self.refused)])
        let session = session(.sqlite, SQLiteDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: DriverError.self) {
            try await self.runAll(["INSERT 1"], on: session, options: .init())
        }

        #expect(connection.statements == ["BEGIN", "INSERT 1", "COMMIT", "ROLLBACK"])
    }

    /// The body swallows the failure and asks to commit. PostgreSQL would
    /// answer COMMIT with a silent rollback, and MySQL would save the rest.
    @Test(arguments: [DriverID.postgres, .mysql])
    func commitAfterAFailureIsReportedAsARollback(driver: DriverID) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("INSERT 2", with: Self.refused)])
        let dialect: any SQLDialect = driver == .mysql ? MySQLDialect() : PostgresDialect()
        let session = session(driver, dialect, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: TransactionRolledBackOnCommit.self) {
            try await TransactionScope.run(on: session) { runner in
                try await runner.run("INSERT 1")
                _ = try? await runner.run("INSERT 2")
                // The transaction can only roll back, so this is not sent.
                _ = try? await runner.run("INSERT 3")
                return (0, .commit)
            }
        }

        let begin = try #require(dialect.transactions.begin)
        #expect(connection.statements == [begin, "INSERT 1", "INSERT 2", "ROLLBACK"])
    }

    /// The caller is cancelled while a statement runs. The ROLLBACK is sent
    /// from a task the cancellation does not reach, and the scope waits for
    /// it, so the transaction is not left open on the connection.
    @Test func rollsBackWhenCallerIsCancelled() async throws {
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let connection = RecordedConnection(matching: .contains, hold: { sql in
            guard sql == "INSERT 1" else { return }
            startedContinuation.yield()
            // Returns as soon as the statement's task is cancelled.
            try? await Task.sleep(for: .seconds(600))
        })
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let run = Task {
            try await TransactionScope.run(on: session) { runner in
                try await runner.run("INSERT 1")
                try await runner.run("INSERT 2")
                return (0, .commit)
            }
        }
        var iterator = started.makeAsyncIterator()
        await iterator.next()
        run.cancel()

        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(connection.statements == ["BEGIN", "INSERT 1", "ROLLBACK"])
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// A stream read by a cancelled task ends as if it were complete, so the
    /// body returns `.commit` for half of the script.
    @Test func doesNotCommitForACancelledCaller() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let run = Task {
            try await TransactionScope.run(on: session) { runner in
                try await runner.run("INSERT 1")
                withUnsafeCurrentTask { $0?.cancel() }
                return (0, .commit)
            }
        }

        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(connection.statements == ["BEGIN", "INSERT 1", "ROLLBACK"])
    }

    // MARK: Engines that keep less than a transaction

    /// MySQL commits each schema change, so a transaction around them would
    /// promise a rollback that undoes nothing.
    @Test func implicitCommitDDLRunsWithoutBegin() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.mysql, MySQLDialect(), on: connection)

        let count = try await TransactionScope.run(
            ["ALTER TABLE t ADD a INT", "ALTER TABLE t ADD b INT"], on: session, changesSchema: true
        )

        #expect(count == 2)
        #expect(connection.statements == ["ALTER TABLE t ADD a INT", "ALTER TABLE t ADD b INT"])
    }

    @Test func transactionalDDLRunsInsideATransaction() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await TransactionScope.run(["ALTER TABLE t ADD a INT"], on: session, changesSchema: true)

        #expect(connection.statements == ["BEGIN TRANSACTION", "ALTER TABLE t ADD a INT", "COMMIT TRANSACTION"])
    }

    @Test func partialApplyReportsAppliedStatements() async throws {
        let statements = ["CREATE USER 'u' IDENTIFIED BY 'Berry-1'", "GRANT SELECT ON a TO 'u'", "GRANT SELECT ON b TO 'u'"]
        let connection = RecordedConnection(matching: .contains, replies: [.fails("ON b", with: Self.refused)])
        let session = session(.mysql, MySQLDialect(), on: connection)

        let error = try await #require(throws: PartialApplyError.self) {
            try await TransactionScope.run(statements, on: session, changesSchema: true)
        }

        #expect(connection.statements == statements)
        #expect(error.applied.count == 2)
        #expect(error.total == 3)
        #expect(error.failedAt.index == 2)
        #expect(error.applied.last == statements[1])
        // What reaches an error message must not carry the new password.
        #expect(!error.applied.joined().contains("Berry-1"))
        #expect(!error.localizedDescription.contains("Berry-1"))
        #expect(error.localizedDescription.contains("2 of 3"))
    }

    /// Nothing was applied, so the server's own error says it all.
    @Test func aFailedFirstStatementIsThrownAsItCame() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("ALTER", with: Self.refused)])
        let session = session(.mysql, MySQLDialect(), on: connection)

        await #expect(throws: DriverError.self) {
            try await TransactionScope.run(["ALTER TABLE t ADD a INT", "SELECT 1"], on: session, changesSchema: true)
        }
        #expect(connection.statements == ["ALTER TABLE t ADD a INT"])
    }

    /// Either half missing leaves the statements on their own: a driver that
    /// reports no transactions, or a dialect that spells none.
    @Test(arguments: [false, true])
    func anEngineWithoutTransactionsIsSentNone(capability: Bool) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("INSERT 2", with: Self.refused)])
        let dialect = TestSQLDialect(transactions: capability ? .none : .sqlite)
        let session = session(.sqlite, dialect, on: connection, transactions: capability)
        #expect(!session.supportsTransactions)

        let error = try await #require(throws: PartialApplyError.self) {
            try await TransactionScope.run(["INSERT 1", "INSERT 2", "INSERT 3"], on: session)
        }

        #expect(error.applied == ["INSERT 1"])
        #expect(connection.statements == ["INSERT 1", "INSERT 2"])
    }

    // MARK: Continuing past failures

    @Test func continueOnErrorUsesSavepointPerStatement() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("INSERT 1", with: Self.refused)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(["INSERT 1", "INSERT 2"], on: session, options: .init(continueOnError: true))

        // A rollback to a savepoint keeps it, so the failed statement's is
        // released too.
        #expect(connection.statements == [
            "BEGIN",
            "SAVEPOINT berrydb_stmt", "INSERT 1", "ROLLBACK TO SAVEPOINT berrydb_stmt", "RELEASE SAVEPOINT berrydb_stmt",
            "SAVEPOINT berrydb_stmt", "INSERT 2", "RELEASE SAVEPOINT berrydb_stmt",
            "COMMIT",
        ])
        #expect(outcome.isAtomic)
        #expect(outcome.failureCount == 1)
        #expect(outcome.kept == 1)
    }

    /// PostgreSQL slows down with many savepoints open in one transaction
    /// (https://www.postgresql.org/docs/current/subxacts.html).
    @Test(arguments: [DriverID.postgres, .mysql, .sqlite])
    func continueOnErrorReleasesEachSuccessfulSavepoint(driver: DriverID) async throws {
        let dialects: [DriverID: any SQLDialect] = [
            .postgres: PostgresDialect(), .mysql: MySQLDialect(), .sqlite: SQLiteDialect(),
        ]
        let connection = RecordedConnection(matching: .contains)
        let session = session(driver, try #require(dialects[driver]), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        _ = try await runAll(
            ["INSERT 1", "INSERT 2", "INSERT 3"], on: session, options: .init(continueOnError: true)
        )

        #expect(connection.statements.filter { $0 == "SAVEPOINT berrydb_stmt" }.count == 3)
        #expect(connection.statements.filter { $0 == "RELEASE SAVEPOINT berrydb_stmt" }.count == 3)
    }

    @Test func continueOnErrorReportsEveryFailureAndRollsBack() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("BAD", with: Self.refused)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let statements = ["INSERT 1", "BAD 2", "INSERT 3", "BAD 4", "INSERT 5"]

        let outcome = try await TransactionScope.run(on: session, options: .init(continueOnError: true)) { runner in
            var failed = 0
            for (offset, sql) in statements.enumerated() {
                if try await runner.run(sql, line: offset + 1) != nil { failed += 1 }
            }
            return (failed, failed > 0 ? .rollback : .commit)
        }

        #expect(outcome.value == 2)
        #expect(outcome.failureCount == 2)
        #expect(outcome.failures.map(\.line) == [2, 4])
        #expect(outcome.failures.map(\.index) == [1, 3])
        #expect(outcome.succeeded == 3)
        #expect(outcome.kept == 0)
        #expect(connection.statements.last == "ROLLBACK")
        #expect(!connection.statements.contains("COMMIT"))
    }

    /// A script can hold millions of statements that all fail.
    @Test func keepsOnlyTheFirstFailures() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("BAD", with: Self.refused)])
        let session = session(.sqlite, SQLiteDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let count = TransactionScope.reportedFailures + 5

        let outcome = try await runAll(
            Array(repeating: "BAD", count: count), on: session, options: .init(continueOnError: true)
        )

        #expect(outcome.failureCount == count)
        #expect(outcome.failures.count == TransactionScope.reportedFailures)
    }

    @Test func sqlServerReusesOneSavepointName() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("INSERT 2", with: Self.refused),
            .rows("XACT_STATE", columns: ["state"], rows: [[.int(1)]]),
        ])
        let session = session(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(
            ["INSERT 1", "INSERT 2", "INSERT 3"], on: session, options: .init(continueOnError: true)
        )

        #expect(connection.statements == [
            "BEGIN TRANSACTION",
            "SAVE TRANSACTION berrydb_stmt", "INSERT 1",
            "SAVE TRANSACTION berrydb_stmt", "INSERT 2", "SELECT XACT_STATE()", "ROLLBACK TRANSACTION berrydb_stmt",
            "SAVE TRANSACTION berrydb_stmt", "INSERT 3",
            "COMMIT TRANSACTION",
        ])
        #expect(outcome.failureCount == 1)
        #expect(outcome.kept == 2)
    }

    /// -1 is a transaction that can only be rolled back as a whole, and 0
    /// one the server already rolled back. Going on would run the rest of
    /// the script outside any transaction.
    @Test(arguments: [Int64(-1), 0])
    func stopsWhenSQLServerLostTheTransaction(state: Int64) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("INSERT 2", with: Self.refused),
            .rows("XACT_STATE", columns: ["state"], rows: [[.int(state)]]),
        ])
        let session = session(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: TransactionEndedByServer.self) {
            try await self.runAll(
                ["INSERT 1", "INSERT 2", "INSERT 3"], on: session, options: .init(continueOnError: true)
            )
        }

        #expect(!connection.statements.contains("INSERT 3"))
        #expect(!connection.statements.contains("ROLLBACK TRANSACTION berrydb_stmt"))
        // SQL Server refuses ROLLBACK when no transaction is open.
        #expect(connection.statements.contains("ROLLBACK TRANSACTION") == (state == -1))
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// A MySQL deadlock rolls the whole transaction back, which the missing
    /// savepoint shows.
    @Test func stopsWhenAnErrorEndedTheTransaction() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("UPDATE", with: DriverError.queryFailed(message: "Deadlock found", code: nil)),
            .fails("ROLLBACK TO", with: Self.noSavepoint),
        ])
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let error = try await #require(throws: TransactionEndedByServer.self) {
            try await self.runAll(
                ["INSERT 1", "UPDATE t SET a = 1", "INSERT 3"], on: session, options: .init(continueOnError: true)
            )
        }

        #expect(error.localizedDescription.contains("Deadlock found"))
        #expect(!connection.statements.contains("INSERT 3"))
        #expect(connection.statements.last == "ROLLBACK")
    }

    /// The next statement could run on a new connection, outside any
    /// transaction.
    @Test func stopsWhenTheConnectionIsLost() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("INSERT 2", with: DriverError.connectionLost("closed")),
        ])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: DriverError.self) {
            try await self.runAll(
                ["INSERT 1", "INSERT 2", "INSERT 3"], on: session, options: .init(continueOnError: true)
            )
        }

        #expect(!connection.statements.contains("INSERT 3"))
    }

    // MARK: Implicit commits in a script

    /// The CREATE commits what ran before it, so nothing after it is undone
    /// by a rollback and no savepoint exists any more.
    @Test func mysqlDDLDuringContinueOnErrorMarksNonAtomic() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("RELEASE SAVEPOINT", with: Self.noSavepoint), .fails("BAD", with: Self.refused),
        ])
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await TransactionScope.run(on: session, options: .init(continueOnError: true)) { runner in
            #expect(await runner.isAtomic)
            try await runner.run("CREATE TABLE t (id INT)")
            #expect(await !runner.isAtomic)
            try await runner.run("INSERT INTO t VALUES (1)")
            try await runner.run("BAD")
            return (0, .rollback)
        }

        #expect(connection.statements == [
            "START TRANSACTION", "SAVEPOINT berrydb_stmt", "CREATE TABLE t (id INT)", "RELEASE SAVEPOINT berrydb_stmt",
            "INSERT INTO t VALUES (1)", "BAD",
        ])
        #expect(!outcome.isAtomic)
        #expect(outcome.failureCount == 1)
        #expect(outcome.kept == 2)
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// With autocommit off MySQL holds the statements after the one that
    /// committed in a transaction it opened itself, so a run that succeeded
    /// still ends in COMMIT.
    @Test func commitsWhatRanAfterAnImplicitCommit() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("RELEASE SAVEPOINT", with: Self.noSavepoint),
        ])
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(
            ["CREATE TABLE t (id INT)", "INSERT INTO t VALUES (1)"], on: session, options: .init()
        )

        #expect(connection.statements == [
            "START TRANSACTION", "SAVEPOINT berrydb_stmt", "CREATE TABLE t (id INT)", "RELEASE SAVEPOINT berrydb_stmt",
            "INSERT INTO t VALUES (1)", "COMMIT",
        ])
        #expect(!outcome.isAtomic)
        #expect(outcome.kept == 2)
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// Without `continueOnError` only a statement that may commit is probed.
    /// A CALL whose procedure commits nothing keeps the transaction.
    @Test func probesOnlyStatementsThatMayCommit() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(["INSERT 1", "CALL p()"], on: session, options: .init())

        #expect(connection.statements == [
            "START TRANSACTION", "INSERT 1", "SAVEPOINT berrydb_stmt", "CALL p()", "RELEASE SAVEPOINT berrydb_stmt", "COMMIT",
        ])
        #expect(outcome.isAtomic)
    }

    /// A DDL statement commits even when it then fails, and one the server
    /// refused before that keeps the transaction. The savepoint tells which.
    @Test(arguments: [true, false])
    func aFailedDDLStatementMayHaveCommitted(committed: Bool) async throws {
        var replies = [RecordedConnection.Reply.fails("DROP TABLE", with: Self.refused)]
        if committed { replies.append(.fails("ROLLBACK TO", with: Self.noSavepoint)) }
        let connection = RecordedConnection(matching: .contains, replies: replies)
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await TransactionScope.run(on: session) { runner -> (Bool, TransactionScope.End) in
            try await runner.run("INSERT 1")
            do {
                try await runner.run("DROP TABLE missing")
            } catch {
                return (true, .rollback)
            }
            return (false, .commit)
        }

        #expect(outcome.value)
        #expect(outcome.isAtomic == !committed)
        #expect(outcome.kept == (committed ? 1 : 0))
        #expect((connection.statements.last == "ROLLBACK") == !committed)
    }

    /// Dumps turn autocommit off and commit at the end. Once a statement has
    /// committed the transaction there is none left to protect from them.
    @Test func transactionControlPassesOnceTheTransactionIsGone() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("RELEASE SAVEPOINT", with: Self.noSavepoint),
        ])
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(
            ["DROP TABLE t", "SET autocommit=0", "INSERT 1", "COMMIT"], on: session, options: .init()
        )

        // The script's own COMMIT, then the one that ends the run.
        #expect(connection.statements.suffix(4) == ["SET autocommit=0", "INSERT 1", "COMMIT", "COMMIT"])
        #expect(outcome.failureCount == 0)
        #expect(!outcome.isAtomic)
    }

    // MARK: Transaction statements in the script

    @Test(arguments: ["BEGIN", "START TRANSACTION", "COMMIT", "ROLLBACK", "SAVEPOINT a", "END"])
    func refusesTransactionControlInsideScope(statement: String) async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let error = try await #require(throws: TransactionControlRefused.self) {
            try await self.runAll(["INSERT 1", statement, "INSERT 2"], on: session, options: .init())
        }

        #expect(error.line == 2)
        #expect(connection.statements == ["BEGIN", "INSERT 1", "ROLLBACK"])
    }

    /// With `continueOnError` the refusal is one of the failures reported.
    @Test func aRefusedStatementCountsAsAFailure() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(["COMMIT", "INSERT 2"], on: session, options: .init(continueOnError: true))

        #expect(outcome.failures.map(\.line) == [1])
        #expect(connection.statements.filter { $0 == "COMMIT" }.count == 1)
        #expect(connection.statements.last == "COMMIT")
    }

    /// T-SQL needs no separator between statements, so the COMMIT is not
    /// where the text starts. A procedure's body does not run when it is
    /// created.
    @Test func findsTransactionControlAfterAnotherTransactSQLStatement() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let procedure = "CREATE PROCEDURE p AS BEGIN TRANSACTION INSERT INTO t VALUES (1) COMMIT"

        await #expect(throws: TransactionControlRefused.self) {
            try await self.runAll(["INSERT INTO t VALUES (1) COMMIT"], on: session, options: .init())
        }
        _ = try await runAll([procedure], on: session, options: .init())

        #expect(connection.statements == [
            "BEGIN TRANSACTION", "SELECT XACT_STATE()", "ROLLBACK TRANSACTION",
            "BEGIN TRANSACTION", procedure, "COMMIT TRANSACTION",
        ])
    }

    /// A script imported without a transaction may hold its own.
    @Test func sendsTransactionControlWhenItOpensNone() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(
            ["BEGIN", "INSERT 1", "COMMIT"], on: session, options: .init(opensTransaction: false)
        )

        #expect(connection.statements == ["BEGIN", "INSERT 1", "COMMIT"])
        #expect(!outcome.isAtomic)
    }

    // MARK: Callers

    /// The importer replays a failed batch to find its line, and that replay
    /// must never be saved.
    @Test func pinpointAlwaysRollsBack() async throws {
        // Only the three-row batch fails, so every replayed row succeeds.
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("('1'),\n  ('2')", with: Self.refused),
        ])
        let session = session(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await CSVImporter.import(
            records: (1...3).map { CSVParser.Record(line: $0 + 1, fields: ["\($0)"]) },
            into: TableRef(name: "t"), mapping: [.init(csvIndex: 0, tableColumn: "id")], on: session
        )

        #expect(result.insertedRows == 0)
        #expect(result.failure?.line == 2)
        let statements = connection.statements
        #expect(statements.filter { $0 == "BEGIN TRANSACTION" }.count == 2)
        #expect(statements.filter { $0 == "ROLLBACK TRANSACTION" }.count == 2)
        #expect(!statements.contains("COMMIT TRANSACTION"))
        #expect(statements.last == "ROLLBACK TRANSACTION")
    }

    /// The body pulls each statement as the one before it has run, so a
    /// script of any size needs no array.
    @Test func streamingBodyRunsWithoutPrebuiltArray() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.sqlite, SQLiteDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await TransactionScope.run(on: session) { runner in
            var produced = 0
            let source = AsyncStream<String>(unfolding: {
                // One BEGIN and every statement before this one was sent.
                let sent = connection.statements.count - 1
                return sent < 3 ? "INSERT \(sent)" : nil
            })
            for await sql in source {
                #expect(connection.statements.count == produced + 1)
                try await runner.run(sql)
                produced += 1
            }
            return (produced, .commit)
        }

        #expect(outcome.value == 3)
        #expect(connection.statements == ["BEGIN", "INSERT 0", "INSERT 1", "INSERT 2", "COMMIT"])
    }
}
