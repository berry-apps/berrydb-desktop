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
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(["INSERT 1", "INSERT 2"], on: session, options: .init())

        #expect(connection.statementsWithoutProbe == ["BEGIN", "INSERT 1", "INSERT 2", "COMMIT"])
        #expect(outcome.isAtomic)
        #expect(outcome.succeeded == 2)
        #expect(outcome.kept == 2)
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// A scope that may only read would keep the other writers of a SQLite
    /// file waiting.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite], [true, false])
    func onlyAScopeThatWritesTakesTheLockAsItBegins(driver: DriverID, writes: Bool) async throws {
        let dialects: [DriverID: any SQLDialect] = [
            .postgres: PostgresDialect(), .mysql: MySQLDialect(), .sqlserver: SQLServerDialect(), .sqlite: SQLiteDialect(),
        ]
        let dialect = try #require(dialects[driver])
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(dialect.transactions)])
        let session = session(driver, dialect, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        var options = TransactionScope.Options()
        options.writes = writes

        _ = try await runAll(["SELECT 1"], on: session, options: options)

        let begin = writes && driver == .sqlite ? "BEGIN IMMEDIATE" : dialect.transactions.begin
        #expect(connection.statementsWithoutProbe.first == begin)
    }

    @Test func rollsBackWhenTheBodyAsksTo() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await TransactionScope.run(on: session) { runner in
            try await runner.run("INSERT 1")
            return ("done", .rollback)
        }

        #expect(connection.statementsWithoutProbe == ["BEGIN", "INSERT 1", "ROLLBACK"])
        #expect(outcome.value == "done")
        #expect(outcome.succeeded == 1)
        #expect(outcome.kept == 0)
    }

    @Test func rollsBackAndRethrowsWhatTheBodyThrows() async throws {
        struct Unreadable: Error {}
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: Unreadable.self) {
            try await TransactionScope.run(on: session) { runner -> (Int, TransactionScope.End) in
                try await runner.run("INSERT 1")
                throw Unreadable()
            }
        }

        #expect(connection.statementsWithoutProbe == ["BEGIN", "INSERT 1", "ROLLBACK"])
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
        let dialect: any SQLDialect = driver == .mysql ? MySQLDialect() : PostgresDialect()
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(dialect.transactions), .fails("INSERT 2", with: Self.refused),
        ])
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
        #expect(connection.statementsWithoutProbe == [begin, "INSERT 1", "INSERT 2", "ROLLBACK"])
    }

    /// The caller is cancelled while a statement runs. The ROLLBACK is sent
    /// from a task the cancellation does not reach, and the scope waits for
    /// it, so the transaction is not left open on the connection.
    @Test func rollsBackWhenCallerIsCancelled() async throws {
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: { sql in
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
        #expect(connection.statementsWithoutProbe == ["BEGIN", "INSERT 1", "ROLLBACK"])
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// A stream read by a cancelled task ends as if it were complete, so the
    /// body returns `.commit` for half of the script.
    @Test func doesNotCommitForACancelledCaller() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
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
        #expect(connection.statementsWithoutProbe == ["BEGIN", "INSERT 1", "ROLLBACK"])
    }

    // MARK: Engines that keep less than a transaction

    /// MySQL commits each schema change, so a transaction around them would
    /// promise a rollback that undoes nothing.
    @Test func implicitCommitDDLRunsWithoutBegin() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql)])
        let session = session(.mysql, MySQLDialect(), on: connection)

        let count = try await TransactionScope.run(
            ["ALTER TABLE t ADD a INT", "ALTER TABLE t ADD b INT"], on: session, changesSchema: true
        )

        #expect(count == 2)
        #expect(connection.statementsWithoutProbe == ["ALTER TABLE t ADD a INT", "ALTER TABLE t ADD b INT"])
    }

    @Test func transactionalDDLRunsInsideATransaction() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL)])
        let session = session(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await TransactionScope.run(["ALTER TABLE t ADD a INT"], on: session, changesSchema: true)

        #expect(connection.statementsWithoutProbe == ["BEGIN TRANSACTION", "ALTER TABLE t ADD a INT", "COMMIT TRANSACTION"])
    }

    @Test func partialApplyReportsAppliedStatements() async throws {
        let statements = ["CREATE USER 'u' IDENTIFIED BY 'Berry-1'", "GRANT SELECT ON a TO 'u'", "GRANT SELECT ON b TO 'u'"]
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.mysql), .fails("ON b", with: Self.refused),
        ])
        let session = session(.mysql, MySQLDialect(), on: connection)

        let error = try await #require(throws: PartialApplyError.self) {
            try await TransactionScope.run(statements, on: session, changesSchema: true)
        }

        #expect(connection.statementsWithoutProbe == statements)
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
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.mysql), .fails("ALTER", with: Self.refused),
        ])
        let session = session(.mysql, MySQLDialect(), on: connection)

        await #expect(throws: DriverError.self) {
            try await TransactionScope.run(["ALTER TABLE t ADD a INT", "SELECT 1"], on: session, changesSchema: true)
        }
        #expect(connection.statementsWithoutProbe == ["ALTER TABLE t ADD a INT"])
    }

    /// The whole run was undone, and the caller wants to know by what.
    @Test func aFailureThatUndidEverythingNamesItsStatementWhereAsked() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.transactSQL), .fails("ADD b", with: Self.refused),
        ])
        let session = session(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let error = try await #require(throws: UndoneApplyError.self) {
            try await TransactionScope.run(
                ["ALTER TABLE t ADD a INT", "ALTER TABLE t ADD b INT"], on: session, changesSchema: true, namesFailure: true
            )
        }

        #expect(error.failedAt.index == 1)
        #expect(error.failedStatement == "ALTER TABLE t ADD b INT")
        #expect(error.total == 2)
        #expect(!error.failedMayBeApplied)
        #expect(error.localizedDescription.contains("refused"))
    }

    /// The connection went while the server was to save them.
    @Test func aCommitWithoutAnAnswerIsUnconfirmed() async throws {
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres), .fails("COMMIT", with: DriverError.connectionLost("reset"))]
        )
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let error = try await #require(throws: UnconfirmedApplyError.self) {
            try await TransactionScope.run(["ALTER TABLE t ADD a INT"], on: session, changesSchema: true, namesFailure: true)
        }
        #expect(error.total == 1)

        // Before the last statement ran, the connection takes them with it.
        await #expect(throws: DriverError.self) {
            try await TransactionScope.run(
                ["ALTER TABLE t ADD a INT"], on: session, changesSchema: true, namesFailure: true,
                check: { throw DriverError.connectionLost("reset") }
            )
        }
    }

    /// A stop after the last statement comes before the COMMIT, so nothing is
    /// applied, and that is certain. Where each statement stands alone it
    /// comes too late to undo any.
    @Test func aStopBeforeTheCommitIsNoDoubt() async throws {
        let stop: @Sendable () async throws -> Void = { withUnsafeCurrentTask { $0?.cancel() } }
        let atomic = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = session(.postgres, PostgresDialect(), on: atomic)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        // No statement, since one that is running would end by the stop.
        await #expect(throws: CancellationError.self) {
            try await Task {
                try await TransactionScope.run([], on: session, changesSchema: true, namesFailure: true, check: stop)
            }.value
        }
        #expect(atomic.statementsWithoutProbe.contains("ROLLBACK"))
        #expect(!atomic.statementsWithoutProbe.contains("COMMIT"))

        let alone = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql)])
        let other = self.session(.mysql, MySQLDialect(), on: alone)
        await #expect(throws: UnconfirmedApplyError.self) {
            try await Task {
                try await TransactionScope.run([], on: other, changesSchema: true, namesFailure: true, check: stop)
            }.value
        }
    }

    /// The stop came in time, but the server refused the ROLLBACK, so the
    /// statements can still be in an open transaction. One that was lost
    /// with its connection is undone.
    @Test(arguments: [false, true])
    func aRefusedRollbackIsNoProofOfAnUndo(isLost: Bool) async throws {
        let failure: any Error = isLost ? DriverError.connectionLost("reset") : Self.refused
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres), .fails("ROLLBACK", with: failure)]
        )
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let stop: @Sendable () async throws -> Void = { withUnsafeCurrentTask { $0?.cancel() } }
        let run = Task {
            try await TransactionScope.run([], on: session, changesSchema: true, namesFailure: true, check: stop)
        }
        let result = await run.result
        #expect(connection.statementsWithoutProbe.contains("ROLLBACK"))
        guard case .failure(let error) = result else { Issue.record("no error"); return }
        #expect((error is UnconfirmedApplyError) == !isLost)
        #expect((error is CancellationError) == isLost)
    }

    /// The SSH connection drops as the run is stopped. The ROLLBACK is held
    /// back then, and without a COMMIT the server undoes the statements by
    /// itself.
    @Test func aRollbackHeldBackByADropIsAnUndo() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let dropAndStop: @Sendable () async throws -> Void = {
            _ = session.suspend()
            withUnsafeCurrentTask { $0?.cancel() }
        }
        await #expect(throws: CancellationError.self) {
            try await Task {
                try await TransactionScope.run([], on: session, changesSchema: true, namesFailure: true, check: dropAndStop)
            }.value
        }
        #expect(connection.statementsWithoutProbe == ["BEGIN"])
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
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.postgres), .fails("INSERT 1", with: Self.refused),
        ])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(["INSERT 1", "INSERT 2"], on: session, options: .init(continueOnError: true))

        // A rollback to a savepoint keeps it, so the failed statement's is
        // released too.
        #expect(connection.statementsWithoutProbe == [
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
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(try #require(dialects[driver]).transactions),
        ])
        let session = session(driver, try #require(dialects[driver]), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        _ = try await runAll(
            ["INSERT 1", "INSERT 2", "INSERT 3"], on: session, options: .init(continueOnError: true)
        )

        #expect(connection.statementsWithoutProbe.filter { $0 == "SAVEPOINT berrydb_stmt" }.count == 3)
        #expect(connection.statementsWithoutProbe.filter { $0 == "RELEASE SAVEPOINT berrydb_stmt" }.count == 3)
    }

    @Test func continueOnErrorReportsEveryFailureAndRollsBack() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.postgres), .fails("BAD", with: Self.refused),
        ])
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
        #expect(connection.statementsWithoutProbe.last == "ROLLBACK")
        #expect(!connection.statementsWithoutProbe.contains("COMMIT"))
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
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL), 
            .fails("INSERT 2", with: Self.refused),
            .rows("XACT_STATE", columns: ["state"], rows: [[.int(1)]]),
        ])
        let session = session(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(
            ["INSERT 1", "INSERT 2", "INSERT 3"], on: session, options: .init(continueOnError: true)
        )

        #expect(connection.statementsWithoutProbe == [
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
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL), 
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

        #expect(!connection.statementsWithoutProbe.contains("INSERT 3"))
        #expect(!connection.statementsWithoutProbe.contains("ROLLBACK TRANSACTION berrydb_stmt"))
        // SQL Server refuses ROLLBACK when no transaction is open.
        #expect(connection.statementsWithoutProbe.contains("ROLLBACK TRANSACTION") == (state == -1))
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// A MySQL deadlock rolls the whole transaction back, which the missing
    /// savepoint shows.
    @Test func stopsWhenAnErrorEndedTheTransaction() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql), 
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
        #expect(!connection.statementsWithoutProbe.contains("INSERT 3"))
        #expect(connection.statementsWithoutProbe.last == "ROLLBACK")
    }

    /// The next statement could run on a new connection, outside any
    /// transaction.
    @Test func stopsWhenTheConnectionIsLost() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres), 
            .fails("INSERT 2", with: DriverError.connectionLost("closed")),
        ])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: DriverError.self) {
            try await self.runAll(
                ["INSERT 1", "INSERT 2", "INSERT 3"], on: session, options: .init(continueOnError: true)
            )
        }

        #expect(!connection.statementsWithoutProbe.contains("INSERT 3"))
    }

    // MARK: Implicit commits in a script

    /// The CREATE commits what ran before it, so nothing after it is undone
    /// by a rollback and no savepoint exists any more.
    @Test func mysqlDDLDuringContinueOnErrorMarksNonAtomic() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql), 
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

        #expect(connection.statementsWithoutProbe == [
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
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql), 
            .fails("RELEASE SAVEPOINT", with: Self.noSavepoint),
        ])
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(
            ["CREATE TABLE t (id INT)", "INSERT INTO t VALUES (1)"], on: session, options: .init()
        )

        #expect(connection.statementsWithoutProbe == [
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
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql)])
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(["INSERT 1", "CALL p()"], on: session, options: .init())

        #expect(connection.statementsWithoutProbe == [
            "START TRANSACTION", "INSERT 1", "SAVEPOINT berrydb_stmt", "CALL p()", "RELEASE SAVEPOINT berrydb_stmt", "COMMIT",
        ])
        #expect(outcome.isAtomic)
    }

    /// A DDL statement commits even when it then fails, and one the server
    /// refused before that keeps the transaction. The savepoint tells which.
    @Test(arguments: [true, false])
    func aFailedDDLStatementMayHaveCommitted(committed: Bool) async throws {
        var replies = [RecordedConnection.Reply.noTransactionIsOpen(.mysql), .fails("DROP TABLE", with: Self.refused)]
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
        #expect((connection.statementsWithoutProbe.last == "ROLLBACK") == !committed)
    }

    /// Dumps turn autocommit off and commit at the end. Once a statement has
    /// committed the transaction there is none left to protect from them.
    @Test func transactionControlPassesOnceTheTransactionIsGone() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql), 
            .fails("RELEASE SAVEPOINT", with: Self.noSavepoint),
        ])
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(
            ["DROP TABLE t", "SET autocommit=0", "INSERT 1", "COMMIT"], on: session, options: .init()
        )

        // The script's own COMMIT, then the one that ends the run.
        #expect(connection.statementsWithoutProbe.suffix(4) == ["SET autocommit=0", "INSERT 1", "COMMIT", "COMMIT"])
        #expect(outcome.failureCount == 0)
        #expect(!outcome.isAtomic)
    }

    // MARK: Transaction statements in the script

    @Test(arguments: ["BEGIN", "START TRANSACTION", "COMMIT", "ROLLBACK", "SAVEPOINT a", "END"])
    func refusesTransactionControlInsideScope(statement: String) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let error = try await #require(throws: TransactionControlRefused.self) {
            try await self.runAll(["INSERT 1", statement, "INSERT 2"], on: session, options: .init())
        }

        #expect(error.line == 2)
        #expect(connection.statementsWithoutProbe == ["BEGIN", "INSERT 1", "ROLLBACK"])
    }

    /// With `continueOnError` the refusal is one of the failures reported.
    @Test func aRefusedStatementCountsAsAFailure() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(["COMMIT", "INSERT 2"], on: session, options: .init(continueOnError: true))

        #expect(outcome.failures.map(\.line) == [1])
        #expect(connection.statementsWithoutProbe.filter { $0 == "COMMIT" }.count == 1)
        #expect(connection.statementsWithoutProbe.last == "COMMIT")
    }

    /// T-SQL needs no separator between statements, so the COMMIT is not
    /// where the text starts. A procedure's body does not run when it is
    /// created.
    @Test func findsTransactionControlAfterAnotherTransactSQLStatement() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL)])
        let session = session(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let procedure = "CREATE PROCEDURE p AS BEGIN TRANSACTION INSERT INTO t VALUES (1) COMMIT"

        await #expect(throws: TransactionControlRefused.self) {
            try await self.runAll(["INSERT INTO t VALUES (1) COMMIT"], on: session, options: .init())
        }
        _ = try await runAll([procedure], on: session, options: .init())

        #expect(connection.statementsWithoutProbe == [
            "BEGIN TRANSACTION", "SELECT XACT_STATE()", "ROLLBACK TRANSACTION",
            "BEGIN TRANSACTION", procedure, "COMMIT TRANSACTION",
        ])
    }

    /// A script imported without a transaction may hold its own.
    @Test func sendsTransactionControlWhenItOpensNone() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = try await runAll(
            ["BEGIN", "INSERT 1", "COMMIT"], on: session, options: .init(opensTransaction: false)
        )

        #expect(connection.statementsWithoutProbe == ["BEGIN", "INSERT 1", "COMMIT"])
        #expect(!outcome.isAtomic)
    }

    // MARK: Callers

    /// The importer replays a failed batch to find its line, and that replay
    /// must never be saved.
    @Test func pinpointAlwaysRollsBack() async throws {
        // Only the three-row batch fails, so every replayed row succeeds.
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL), 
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
        let statements = connection.statementsWithoutProbe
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

    // MARK: Inside a transaction that is already open

    /// A session whose transaction `TransactionController` opened, on a
    /// connection that reports no transaction state unless a test sets one.
    @MainActor
    private func sessionInManualTransaction(
        _ driver: DriverID, _ dialect: any SQLDialect, on connection: RecordedConnection
    ) async -> Session {
        let session = session(driver, dialect, on: connection)
        #expect(await TransactionController(session: session).begin(session: session))
        return session
    }

    /// The connection of SQL Server and libSQL reports the state, so the
    /// scope asks nothing else.
    @Test(arguments: [true, false])
    func usesSavepointWhenServerReportsOpenTransaction(succeeds: Bool) async throws {
        let connection = RecordedConnection(
            matching: .contains, replies: succeeds ? [] : [.fails("INSERT 2", with: Self.refused)]
        )
        let session = session(.libsql, SQLiteDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await connection.reportServerTransactionState(.open)

        do {
            try await TransactionScope.run(["INSERT 1", "INSERT 2"], on: session)
            #expect(succeeds)
        } catch {
            #expect(!succeeds)
            #expect(error.localizedDescription == Self.refused.localizedDescription)
        }

        let undo = succeeds ? [] : ["ROLLBACK TO SAVEPOINT berrydb_apply_1"]
        #expect(connection.statements
            == ["SAVEPOINT berrydb_apply_1", "INSERT 1", "INSERT 2"] + undo + ["RELEASE SAVEPOINT berrydb_apply_1"])
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// PostgreSQL's connection reports nothing. It accepts the savepoint only
    /// inside a transaction, so the savepoint is also the question.
    @Test func postgresJoinsTheTransactionItsSavepointFinds() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await TransactionScope.run(["CREATE TABLE t (id INT)"], on: session, changesSchema: true)

        #expect(connection.statements == [
            "SAVEPOINT berrydb_apply_1", "CREATE TABLE t (id INT)", "RELEASE SAVEPOINT berrydb_apply_1",
        ])
        // The statements sent so far did not tell the app about it.
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    @Test func postgresFallsBackToBeginWhenSavepointRefused() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await TransactionScope.run(["INSERT 1"], on: session)

        #expect(connection.statements == ["SAVEPOINT berrydb_apply_1", "BEGIN", "INSERT 1", "COMMIT"])
    }

    /// A transaction that already failed refuses the savepoint as well, and
    /// then the BEGIN. The user still has it to roll back.
    @Test func aFailedPostgresTransactionRunsNothing() async throws {
        let aborted = DriverError.queryFailed(message: "current transaction is aborted", code: nil)
        let connection = RecordedConnection(replies: [
            .completes("BEGIN READ WRITE"), .fails("SAVEPOINT berrydb_apply_1", with: aborted),
            .fails("BEGIN", with: aborted),
        ])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        for try await _ in QueryService.execute("BEGIN READ WRITE", on: session, recordHistory: false) {}

        let error = try await #require(throws: DriverError.self) {
            try await TransactionScope.run(["INSERT 1"], on: session)
        }

        #expect(error.localizedDescription == aborted.localizedDescription)
        #expect(!connection.statements.contains("INSERT 1"))
        #expect(SessionStateTracker.shared.openTransactionOrigin(for: session.id) == .statement)
    }

    /// The first change would commit the user's work, whoever opened the
    /// transaction. Nothing is sent but the question.
    @Test func refusesImplicitCommitDDLInsideOpenTransaction() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = await sessionInManualTransaction(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: OpenTransactionRefusal.schemaChange) {
            try await TransactionScope.run(["ALTER TABLE t ADD a INT"], on: session, changesSchema: true)
        }

        #expect(connection.statementsWithoutProbe == ["START TRANSACTION", "SELECT @@autocommit"])
        #expect(SessionStateTracker.shared.openTransactionOrigin(for: session.id) == .manual)
    }

    /// A script's schema change and a CALL, whose procedure may commit, are
    /// refused one by one, and the rest of the script is undone.
    @Test(arguments: ["CREATE TABLE u (id INT)", "CALL p()"])
    func refusesAStatementThatMayCommitTheOpenTransaction(statement: String) async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = await sessionInManualTransaction(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: OpenTransactionRefusal.statementMayCommit(line: 2)) {
            try await self.runAll(["INSERT 1", statement], on: session, options: .init())
        }

        #expect(!connection.statements.contains(statement))
        #expect(connection.statements.suffix(2) == [
            "ROLLBACK TO SAVEPOINT berrydb_apply_1", "RELEASE SAVEPOINT berrydb_apply_1",
        ])
    }

    /// The transaction was opened by a statement, which on MySQL is all the
    /// app knows about it.
    @Test func mysqlRefusesWhenTrackerOpenButControllerInactive() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("@@autocommit", columns: ["@@autocommit"], rows: [[.int(1)]]),
        ])
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        for try await _ in QueryService.execute("START TRANSACTION", on: session, recordHistory: false) {}

        await #expect(throws: OpenTransactionRefusal.openedElsewhere) {
            try await TransactionScope.run(["INSERT 1"], on: session)
        }

        #expect(!connection.statements.contains("INSERT 1"))
        #expect(!connection.statements.contains("COMMIT"))
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    @Test func mysqlJoinsTheManualTransaction() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = await sessionInManualTransaction(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await TransactionScope.run(["INSERT 1"], on: session)

        #expect(connection.statements == [
            "START TRANSACTION", "SAVEPOINT berrydb_apply_1", "RELEASE SAVEPOINT berrydb_apply_1",
            "SAVEPOINT berrydb_apply_1", "INSERT 1", "RELEASE SAVEPOINT berrydb_apply_1",
        ])
    }

    /// A schema change typed in the editor committed the manual transaction,
    /// and no keyword said so. A savepoint alone would undo nothing then.
    @Test func mysqlOpensATransactionWhenTheManualOneIsGone() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql)])
        let session = await sessionInManualTransaction(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await TransactionScope.run(["INSERT 1"], on: session)

        #expect(connection.statementsWithoutProbe == ["START TRANSACTION", "START TRANSACTION", "INSERT 1", "COMMIT"])
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// With autocommit off every statement waits for a COMMIT, so the edits
    /// do too. A schema change stays refused, and committing first would not
    /// help, since the next transaction is open at once.
    @Test func mysqlWithAutocommitOffJoinsAndRefusesSchemaChanges() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("@@autocommit", columns: ["@@autocommit"], rows: [[.int(0)]]),
        ])
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await TransactionScope.run(["INSERT 1"], on: session)
        await #expect(throws: OpenTransactionRefusal.schemaChangeWithoutAutocommit) {
            try await TransactionScope.run(["ALTER TABLE t ADD a INT"], on: session, changesSchema: true)
        }

        #expect(connection.statementsWithoutProbe == ["SELECT @@autocommit", "INSERT 1", "SELECT @@autocommit"])
    }

    /// `ROLLBACK TRANSACTION <savepoint>` names no transaction, and reading it
    /// as the end of one would hide the user's. The connection reports
    /// nothing here, so this rests on the tracker's own reading.
    @Test func sqlServerSavepointRollbackKeepsTrackerOpen() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("INSERT 2", with: Self.refused), .rows("XACT_STATE", columns: ["state"], rows: [[.int(1)]]),
        ])
        let session = await sessionInManualTransaction(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: DriverError.self) {
            try await TransactionScope.run(["INSERT 1", "INSERT 2"], on: session)
        }

        #expect(connection.statements == [
            "BEGIN TRANSACTION", "SAVE TRANSACTION berrydb_apply_1", "INSERT 1", "INSERT 2", "SELECT XACT_STATE()",
            "ROLLBACK TRANSACTION berrydb_apply_1",
        ])
        #expect(SessionStateTracker.shared.openTransactionOrigin(for: session.id) == .manual)
    }

    /// The error took the user's transaction with it, which matters more to
    /// them than the statement that failed. At -1 only a full rollback is
    /// left, and at 0 the server has done it.
    @Test(arguments: [Int64(-1), 0])
    func reportsAnOpenTransactionLostOnSQLServer(state: Int64) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("INSERT 1", with: Self.refused), .rows("XACT_STATE", columns: ["state"], rows: [[.int(state)]]),
        ])
        let session = await sessionInManualTransaction(.sqlserver, SQLServerDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let error = try await #require(throws: OpenTransactionLost.self) {
            try await TransactionScope.run(["INSERT 1"], on: session)
        }

        #expect(error.localizedDescription.contains("refused"))
        #expect(connection.statements.contains("ROLLBACK TRANSACTION") == (state == -1))
        #expect(!connection.statements.contains("ROLLBACK TRANSACTION berrydb_apply_1"))
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// A MySQL deadlock rolls the whole transaction back. The missing
    /// savepoint shows it, with and without a savepoint per statement.
    @Test(arguments: [true, false])
    func reportsAnOpenTransactionLostToADeadlock(continueOnError: Bool) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("UPDATE", with: DriverError.queryFailed(message: "Deadlock found", code: nil)),
            .fails("ROLLBACK TO", with: Self.noSavepoint),
        ])
        let session = await sessionInManualTransaction(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let error = try await #require(throws: OpenTransactionLost.self) {
            try await self.runAll(
                ["UPDATE t SET a = 1", "INSERT 2"], on: session, options: .init(continueOnError: continueOnError)
            )
        }

        #expect(error.localizedDescription.contains("Deadlock found"))
        #expect(!connection.statements.contains("INSERT 2"))
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// The run ends with what stopped it. That the open transaction is gone
    /// is told once for the session, not as an error of the server.
    @Test(arguments: [true, false])
    func aDropInsideAnOpenTransactionIsNoErrorOfTheServer(isStopped: Bool) async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = await sessionInManualTransaction(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let error = try await #require(throws: DriverError.self) {
            try await TransactionScope.run(on: session) { runner -> (Int, TransactionScope.End) in
                try await runner.run("INSERT 1")
                _ = session.suspend()
                if isStopped { throw CancellationError() }
                try await runner.run("INSERT 2")
                return (2, .commit)
            }
        }

        #expect(error.localizedDescription == DriverError.notSent(.connectionDown).localizedDescription)
        #expect(connection.statementsWithoutProbe.last == "INSERT 1")
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// A cancelled run undoes its own statements and leaves the rest.
    @Test func cancellingInsideAnOpenTransactionKeepsIt() async throws {
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let connection = RecordedConnection(matching: .contains, hold: { sql in
            guard sql == "INSERT 1" else { return }
            startedContinuation.yield()
            try? await Task.sleep(for: .seconds(600))
        })
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let run = Task { try await TransactionScope.run(["INSERT 1", "INSERT 2"], on: session) }
        var iterator = started.makeAsyncIterator()
        await iterator.next()
        run.cancel()

        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(connection.statements == [
            "SAVEPOINT berrydb_apply_1", "INSERT 1", "ROLLBACK TO SAVEPOINT berrydb_apply_1",
            "RELEASE SAVEPOINT berrydb_apply_1",
        ])
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// The replay of a failed batch stays inside the user's transaction too.
    @Test func csvImportInsideAnOpenTransactionKeepsIt() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("('1')", with: Self.refused)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await CSVImporter.import(
            records: [CSVParser.Record(line: 2, fields: ["1"])],
            into: TableRef(name: "t"), mapping: [.init(csvIndex: 0, tableColumn: "id")], on: session
        )

        #expect(result.failure?.line == 2)
        for ending in ["BEGIN", "COMMIT", "ROLLBACK"] { #expect(!connection.statements.contains(ending)) }
        #expect(connection.statements.filter { $0.hasPrefix("RELEASE SAVEPOINT berrydb_apply_") }.count == 2)
    }

    // MARK: One statement that needs no transaction

    private func events(of sql: String, on session: Session) async throws {
        let (events, run) = TransactionScope.stream(sql, on: session)
        do {
            for try await _ in events {}
        } catch {
            await run.value
            throw error
        }
        await run.value
    }

    @Test func aStreamedStatementOpensNoTransaction() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = session(.postgres, PostgresDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await events(of: "EXPLAIN SELECT 1", on: session)

        #expect(connection.statements == ["SAVEPOINT berrydb_apply_1", "EXPLAIN SELECT 1"])
    }

    /// Grid edits are refused here, but a plan changes nothing and an error
    /// ends no transaction on MySQL, so it runs as it is.
    @Test func aStreamedStatementRunsPlainInAMySQLTransactionTheAppDidNotOpen() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.mysql, MySQLDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await events(of: "EXPLAIN SELECT 1", on: session)

        #expect(connection.statements.last == "EXPLAIN SELECT 1")
    }

    // MARK: Who the transaction belongs to

    /// The toolbar offers Commit and Rollback for the user's transaction. For
    /// one that an import holds they would end it half way.
    @MainActor
    @Test func aScopesOwnTransactionIsNotTheUsers() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(.sqlite, SQLiteDialect(), on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController(session: session)

        _ = try await TransactionScope.run(on: session) { runner in
            #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
            #expect(!controller.isActive)
            try await runner.run("INSERT 1")
            return (0, .commit)
        }
        #expect(!controller.isActive)

        for try await _ in QueryService.execute("BEGIN", on: session, recordHistory: false) {}
        #expect(controller.isActive)
    }
}
