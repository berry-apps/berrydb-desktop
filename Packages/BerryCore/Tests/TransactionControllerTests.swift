import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Observation
import Testing

@testable import BerryCore

@Suite("Transaction controller")
@MainActor
struct TransactionControllerTests {
    private func makeSession() async throws -> (ConnectionManager, Session, String) {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-tx-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path))
        return (manager, session, path)
    }

    private func exec(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    @Test func rollbackUndoesUncommittedWork() async throws {
        let (_, session, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try await exec("CREATE TABLE t (id INTEGER PRIMARY KEY)", on: session)

        let tx = TransactionController()
        tx.autoCommit = false
        #expect(await tx.beginIfNeeded(session: session))
        #expect(tx.isActive)

        _ = try await exec("INSERT INTO t VALUES (1)", on: session)
        #expect(await tx.rollback(session: session))
        #expect(!tx.isActive)

        let rows = try await exec("SELECT id FROM t", on: session)
        #expect(rows.isEmpty, "rollback must discard the insert")
    }

    @Test func commitPersistsWork() async throws {
        let (_, session, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try await exec("CREATE TABLE t (id INTEGER PRIMARY KEY)", on: session)

        let tx = TransactionController()
        tx.autoCommit = false
        _ = await tx.beginIfNeeded(session: session)
        _ = try await exec("INSERT INTO t VALUES (7)", on: session)
        #expect(await tx.commit(session: session))
        #expect(!tx.isActive)

        let rows = try await exec("SELECT id FROM t", on: session)
        #expect(rows == [[.int(7)]])
    }

    /// SQLite leaves the transaction open when a deferred key refuses the
    /// COMMIT, so it can be mended and committed again
    /// (https://www.sqlite.org/foreignkeys.html#fk_deferred).
    @Test func aRefusedCommitKeepsTheTransaction() async throws {
        let (_, session, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try await exec("PRAGMA foreign_keys = ON", on: session)
        _ = try await exec(
            "CREATE TABLE t (id INTEGER PRIMARY KEY, parent INT REFERENCES t (id) DEFERRABLE INITIALLY DEFERRED)", on: session
        )
        let tx = TransactionController()
        #expect(await tx.begin(session: session))
        _ = try await exec("INSERT INTO t VALUES (1, 99)", on: session)

        #expect(await !tx.commit(session: session))
        #expect(tx.isActive)

        _ = try await exec("INSERT INTO t VALUES (99, NULL)", on: session)
        #expect(await tx.commit(session: session))
        #expect(!tx.isActive)
    }

    @Test func autoCommitModeOpensNoTransaction() async throws {
        let (_, session, _) = try await makeSession()
        let tx = TransactionController()
        // Default is auto-commit on: beginIfNeeded is a no-op that still
        // reports success so the run proceeds.
        #expect(await tx.beginIfNeeded(session: session))
        #expect(!tx.isActive)
    }

    @Test func switchingAutoCommitOnCommitsOpenTransaction() async throws {
        let (_, session, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try await exec("CREATE TABLE t (id INTEGER PRIMARY KEY)", on: session)

        let tx = TransactionController()
        tx.autoCommit = false
        _ = await tx.beginIfNeeded(session: session)
        _ = try await exec("INSERT INTO t VALUES (5)", on: session)
        // Flipping auto-commit back on commits the pending transaction.
        await tx.setAutoCommit(true, session: session)
        #expect(!tx.isActive)

        let rows = try await exec("SELECT id FROM t", on: session)
        #expect(rows == [[.int(5)]], "switching to auto-commit must commit, not roll back")
    }

    /// Grid edits applied while a manual transaction is open belong to it:
    /// Rollback undoes both, Commit saves both, and an edit that fails undoes
    /// the edits alone.
    @Test func gridApplyInsideManualTransactionKeepsItOpen() async throws {
        let (_, session, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        _ = try await exec("CREATE TABLE t (id INTEGER PRIMARY KEY)", on: session)
        let tx = TransactionController()
        tx.autoCommit = false
        var edits = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        edits.stageInsert(values: ["id": .int(2)])

        #expect(await tx.beginIfNeeded(session: session))
        _ = try await exec("INSERT INTO t VALUES (1)", on: session)
        #expect(try await edits.apply(on: session).statements == 1)
        #expect(tx.isActive)
        #expect(await tx.rollback(session: session))
        #expect(try await exec("SELECT id FROM t", on: session).isEmpty)

        #expect(await tx.beginIfNeeded(session: session))
        _ = try await exec("INSERT INTO t VALUES (1)", on: session)
        try await edits.apply(on: session)
        // The first insert of this change set runs, and the second repeats
        // its key.
        var failing = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        failing.stageInsert(values: ["id": .int(3)])
        failing.stageInsert(values: ["id": .int(3)])
        await #expect(throws: DriverError.self) { try await failing.apply(on: session) }
        #expect(tx.isActive)
        #expect(await tx.commit(session: session))
        #expect(!tx.isActive)
        #expect(try await exec("SELECT id FROM t ORDER BY id", on: session) == [[.int(1)], [.int(2)]])
    }

    /// An error can end the whole transaction, and the toolbar must not go on
    /// offering to commit it. The trigger fails the edit the way SQLite's
    /// ROLLBACK conflict resolution does
    /// (https://www.sqlite.org/lang_createtrigger.html#raise).
    @Test func gridApplyThatEndsTheManualTransactionSaysSo() async throws {
        let (_, session, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        _ = try await exec("CREATE TABLE t (id INTEGER PRIMARY KEY)", on: session)
        _ = try await exec(
            "CREATE TRIGGER g BEFORE INSERT ON t WHEN NEW.id = 2 BEGIN SELECT RAISE(ROLLBACK, 'refused'); END", on: session
        )
        let tx = TransactionController(session: session)
        #expect(await tx.begin(session: session))
        _ = try await exec("INSERT INTO t VALUES (1)", on: session)
        var edits = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        edits.stageInsert(values: ["id": .int(2)])

        let error = try await #require(throws: OpenTransactionLost.self) { try await edits.apply(on: session) }

        #expect(error.localizedDescription.contains("refused"))
        #expect(!tx.isActive)
        #expect(try await exec("SELECT id FROM t", on: session).isEmpty)
    }

    /// The designers' statements are undone with the transaction too.
    @Test func designersInsideManualTransactionKeepItOpen() async throws {
        let (_, session, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let design = TableDesign(name: "t", columns: [
            ColumnDesign(name: "id", type: "INTEGER", isNullable: false, isPrimaryKey: true),
        ])
        var edited = design
        edited.columns.append(ColumnDesign(name: "added", type: "TEXT"))
        let tx = TransactionController(session: session)
        #expect(await tx.begin(session: session))

        try await design.apply(on: session)
        try await TableAlteration(original: design, edited: edited, driver: .sqlite).apply(on: session)

        #expect(tx.isActive)
        #expect(try await exec("SELECT name FROM pragma_table_info('t')", on: session) == [[.text("id")], [.text("added")]])
        #expect(await tx.rollback(session: session))
        #expect(try await exec("SELECT name FROM sqlite_master", on: session).isEmpty)
    }
}

/// A server can end a transaction on its own, as SQL Server does when an
/// error aborts it, and then refuse the COMMIT or ROLLBACK that follows.
/// What the connection reports about the server's transaction decides
/// whether the controller still shows one open after that refusal, and
/// whether the next run in manual mode opens a new one.
@Suite("Transaction controller after the server ended the transaction")
@MainActor
struct TransactionControllerRefusedEndTests {
    private static let noTransaction = DriverError.queryFailed(
        message: "The ROLLBACK TRANSACTION request has no corresponding BEGIN TRANSACTION.", code: 3903
    )
    private static let commitRefused = DriverError.queryFailed(
        message: "The COMMIT TRANSACTION request has no corresponding BEGIN TRANSACTION.", code: 3902
    )
    /// A refusal that leaves the transaction open on the server.
    private static let locked = DriverError.queryFailed(message: "database is locked", code: nil)

    private func session(on connection: RecordedConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .libsql, name: "recorded"),
            connection: connection,
            capabilities: Capabilities(transactions: true), dialect: TestSQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    /// A controller with a transaction opened on `session`.
    private func openTransaction(on session: Session) async -> TransactionController {
        let controller = TransactionController()
        controller.autoCommit = false
        #expect(await controller.beginIfNeeded(session: session))
        #expect(controller.isActive)
        return controller
    }

    @Test func refusedRollbackEndsTransactionTheServerNoLongerHolds() async {
        let connection = RecordedConnection(replies: [
            .completes("BEGIN"), .fails("ROLLBACK", with: Self.noTransaction),
        ])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await connection.reportServerTransactionState(.open)
        let controller = await openTransaction(on: session)

        await connection.reportServerTransactionState(.none)
        let rolledBack = await controller.rollback(session: session)
        #expect(!rolledBack)

        #expect(!controller.isActive)
        #expect(controller.lastError == Self.noTransaction.localizedDescription)
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    @Test func refusedRollbackKeepsTransactionTheServerStillHolds() async {
        let connection = RecordedConnection(replies: [
            .completes("BEGIN"), .fails("ROLLBACK", with: Self.locked),
        ])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await connection.reportServerTransactionState(.open)
        let controller = await openTransaction(on: session)

        let rolledBack = await controller.rollback(session: session)
        #expect(!rolledBack)

        #expect(controller.isActive)
        #expect(controller.lastError == Self.locked.localizedDescription)
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// The path of a connection that reports no transaction state.
    @Test func refusedRollbackWithUnknownServerStateEndsTransaction() async {
        let connection = RecordedConnection(replies: [
            .completes("BEGIN"), .fails("ROLLBACK", with: Self.noTransaction),
        ])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = await openTransaction(on: session)
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)

        let rolledBack = await controller.rollback(session: session)
        #expect(!rolledBack)

        #expect(!controller.isActive)
        #expect(controller.lastError == Self.noTransaction.localizedDescription)
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    @Test func refusedCommitEndsTransactionTheServerNoLongerHolds() async {
        let connection = RecordedConnection(replies: [
            .completes("BEGIN"), .fails("COMMIT", with: Self.commitRefused),
        ])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await connection.reportServerTransactionState(.open)
        let controller = await openTransaction(on: session)

        await connection.reportServerTransactionState(.none)
        let committed = await controller.commit(session: session)
        #expect(!committed)

        #expect(!controller.isActive)
        #expect(controller.lastError == Self.commitRefused.localizedDescription, "the failed commit must stay reported")
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    @Test func refusedCommitKeepsTransactionTheServerStillHolds() async {
        let connection = RecordedConnection(replies: [
            .completes("BEGIN"), .fails("COMMIT", with: Self.locked),
        ])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await connection.reportServerTransactionState(.open)
        let controller = await openTransaction(on: session)

        let committed = await controller.commit(session: session)
        #expect(!committed)

        #expect(controller.isActive)
        #expect(controller.lastError == Self.locked.localizedDescription)
    }

    /// A COMMIT can fail and leave the transaction open to be retried, so
    /// with no report the transaction stays, and a refused ROLLBACK is what
    /// ends it.
    @Test func refusedCommitWithUnknownServerStateKeepsTransactionUntilRollback() async {
        let connection = RecordedConnection(replies: [
            .completes("BEGIN"), .fails("COMMIT", with: Self.commitRefused),
            .fails("ROLLBACK", with: Self.noTransaction),
        ])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = await openTransaction(on: session)

        let committed = await controller.commit(session: session)
        #expect(!committed)
        #expect(controller.isActive)
        #expect(controller.lastError == Self.commitRefused.localizedDescription)

        let rolledBack = await controller.rollback(session: session)
        #expect(!rolledBack)
        #expect(!controller.isActive)
        #expect(connection.statements == ["BEGIN", "COMMIT", "ROLLBACK"])
    }

    /// Without a transaction the run after it would commit each statement on
    /// its own.
    @Test func aStoppedBeginOpensNoTransaction() async {
        let session = session(on: RecordedConnection(replies: [.fails("BEGIN", with: DriverError.cancelled)]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController()
        controller.autoCommit = false
        #expect(await !controller.beginIfNeeded(session: session))
        #expect(!controller.isActive)
        #expect(controller.lastError == DriverError.cancelled.localizedDescription)
    }

    /// The path of a connection that reports no transaction state: what was
    /// stopped can still be open, so both buttons stay.
    @Test(arguments: ["COMMIT", "ROLLBACK"])
    func aStoppedEndKeepsTheTransaction(statement: String) async {
        let session = session(on: RecordedConnection(replies: [
            .completes("BEGIN"), .fails(statement, with: DriverError.cancelled),
        ]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = await openTransaction(on: session)
        controller.onRollback = { Issue.record("nothing was undone") }

        let ended = statement == "COMMIT"
            ? await controller.commit(session: session) : await controller.rollback(session: session)
        #expect(!ended)
        #expect(controller.isActive)
        #expect(controller.lastError == DriverError.cancelled.localizedDescription)
    }

    @Test(arguments: ["COMMIT", "ROLLBACK"])
    func theEndIsToldHoweverItCame(statement: String) async {
        let session = session(on: RecordedConnection(replies: [.completes("BEGIN"), .completes(statement)]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = await openTransaction(on: session)
        let (ended, continuation) = AsyncStream<Bool>.makeStream()
        controller.onEnd = { [weak controller] in continuation.yield(controller?.isActive == false) }

        let isDone = statement == "COMMIT"
            ? await controller.commit(session: session) : await controller.rollback(session: session)
        #expect(isDone)
        var told = ended.makeAsyncIterator()
        #expect(await told.next() == true)
    }

    /// An error can end the transaction on the server between runs. Were
    /// the next run not to open a new one, its statements would commit one
    /// by one while the toolbar still offered Rollback.
    @Test func beginIfNeededOpensNewTransactionAfterTheServerEndedOne() async {
        // The server reports a transaction from each BEGIN on.
        let (begun, beganContinuation) = AsyncStream<Void>.makeStream()
        let (reported, reportedContinuation) = AsyncStream<Void>.makeStream()
        let connection = RecordedConnection(replies: [.completes("BEGIN")], hold: { _ in
            beganContinuation.yield()
            var iterator = reported.makeAsyncIterator()
            await iterator.next()
        })
        let server = Task {
            for await _ in begun {
                await connection.reportServerTransactionState(.open)
                reportedContinuation.yield()
            }
        }
        defer { server.cancel() }
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = await openTransaction(on: session)

        await connection.reportServerTransactionState(.none)
        #expect(await controller.beginIfNeeded(session: session))

        #expect(controller.isActive)
        #expect(connection.statements == ["BEGIN", "BEGIN"])
    }

    @Test func beginIfNeededKeepsTransactionTheServerStillHolds() async {
        let connection = RecordedConnection(replies: [.completes("BEGIN")])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await connection.reportServerTransactionState(.open)
        let controller = await openTransaction(on: session)

        #expect(await controller.beginIfNeeded(session: session))

        #expect(controller.isActive)
        #expect(connection.statements == ["BEGIN"])
    }

    @Test func beginIfNeededWithUnknownServerStateKeepsTransaction() async {
        let connection = RecordedConnection(replies: [.completes("BEGIN")])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = await openTransaction(on: session)

        #expect(await controller.beginIfNeeded(session: session))

        #expect(controller.isActive)
        #expect(connection.statements == ["BEGIN"])
    }

    /// With auto-commit on, no BEGIN, COMMIT or ROLLBACK runs that could
    /// clear a failure shown in the toolbar, so switching the mode does.
    @Test func switchingAutoCommitClearsEarlierFailure() async {
        let connection = RecordedConnection(replies: [.fails("BEGIN", with: Self.locked)])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController()
        controller.autoCommit = false
        let began = await controller.beginIfNeeded(session: session)
        #expect(!began)
        #expect(controller.lastError == Self.locked.localizedDescription)

        await controller.setAutoCommit(true, session: session)

        #expect(controller.lastError == nil)
        #expect(!controller.isActive)
    }

    /// The mode can be off when the workspace opens a session that has no
    /// transactions. The run goes ahead, since each statement stands on its
    /// own there, and nothing claims that a transaction is open.
    @Test func opensNothingOnAnEngineWithoutTransactions() async {
        let connection = RecordedConnection(matching: .contains)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .dynamodb, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true),
            dialect: TestSQLDialect(transactions: .none), driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        let controller = TransactionController()
        controller.autoCommit = false

        #expect(await controller.beginIfNeeded(session: session))
        #expect(!controller.isActive)
        #expect(await !controller.begin(session: session))
        #expect(!controller.isActive)
        #expect(controller.lastError?.contains("Recorded") == true)
        #expect(connection.statements.isEmpty)
    }

    /// A COMMIT typed in the editor ends the transaction the toolbar opened,
    /// and a BEGIN typed there opens one the toolbar can end.
    @Test func followsStatementsTypedInTheEditor() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = await openTransaction(on: session)

        for try await _ in QueryService.execute("COMMIT", on: session, recordHistory: false) {}
        #expect(!controller.isActive)

        for try await _ in QueryService.execute("BEGIN", on: session, recordHistory: false) {}
        #expect(controller.isActive)
        #expect(await controller.rollback(session: session))
        #expect(!controller.isActive)
        #expect(connection.statements == ["BEGIN", "COMMIT", "BEGIN", "ROLLBACK"])
    }

    /// The tracker is not observable, so the controller has to pass its
    /// changes on to the views that read `isActive`.
    @Test func aViewSeesATransactionEndedInTheEditor() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = await openTransaction(on: session)
        // The change the BEGIN itself made arrives on its own turn.
        await Task.yield()

        let (changed, continuation) = AsyncStream<Void>.makeStream()
        withObservationTracking { _ = controller.isActive } onChange: { continuation.yield() }
        for try await _ in QueryService.execute("COMMIT", on: session, recordHistory: false) {}

        var iterator = changed.makeAsyncIterator()
        await iterator.next()
        #expect(!controller.isActive)
    }
}

/// PostgreSQL rolls a failed transaction back when it is asked to commit it,
/// and the driver reports that as `commitRolledBack`. What was applied in the
/// transaction is undone, so whatever still shows it has to be told, whoever
/// sent the COMMIT.
@Suite("Transaction controller after a commit that saved nothing", .timeLimit(.minutes(5)))
@MainActor
struct TransactionControllerRolledBackCommitTests {
    /// Counts the calls of `onRollback`, and waits for one.
    @MainActor
    private final class Undone {
        private(set) var count = 0
        private let stream: AsyncStream<Void>
        private let continuation: AsyncStream<Void>.Continuation

        init(_ controller: TransactionController) {
            (stream, continuation) = AsyncStream<Void>.makeStream()
            controller.onRollback = { [weak self] in
                self?.count += 1
                self?.continuation.yield()
            }
        }

        func wait() async {
            var iterator = stream.makeAsyncIterator()
            await iterator.next()
        }
    }

    private static let failed = DriverError.queryFailed(message: "refused", code: nil)
    private static let rolledBack = RecordedConnection.Reply.fails("COMMIT", with: DriverError.commitRolledBack)

    private func session(
        _ dialect: any SQLDialect = PostgresDialect(), driver: DriverID = .postgres, on connection: RecordedConnection
    ) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    private func execute(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, recordHistory: false) {}
    }

    @Test func commitSaysThatNothingWasSaved() async {
        let session = session(on: RecordedConnection(matching: .contains, replies: [Self.rolledBack]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController(session: session)
        let undone = Undone(controller)
        #expect(await controller.begin(session: session))

        #expect(await !controller.commit(session: session))

        #expect(!controller.isActive)
        #expect(controller.lastError == DriverError.commitRolledBack.localizedDescription)
        await undone.wait()
        #expect(undone.count == 1)
    }

    /// The failure is about the transaction that ended. Beside one opened in
    /// the editor later, "Nothing was saved" would read as if it were about
    /// that one, also after its COMMIT saved it.
    @Test func theFailureGoesOnceAnotherTransactionOpens() async throws {
        let session = session(on: RecordedConnection(matching: .contains, replies: [Self.rolledBack]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController(session: session)
        let undone = Undone(controller)
        #expect(await controller.begin(session: session))
        #expect(await !controller.commit(session: session))
        // The changes the failed COMMIT itself made arrive before this one.
        await undone.wait()
        #expect(controller.lastError != nil)

        let (cleared, continuation) = AsyncStream<Void>.makeStream()
        withObservationTracking { _ = controller.lastError } onChange: { continuation.yield() }
        try await execute("BEGIN", on: session)

        var iterator = cleared.makeAsyncIterator()
        await iterator.next()
        #expect(controller.isActive)
        #expect(controller.lastError == nil)
    }

    /// Without a report from the server a refused ROLLBACK is taken as the end
    /// of the transaction, and that change must not take its reason away.
    @Test func aRefusedRollbackKeepsItsReason() async {
        let session = session(on: RecordedConnection(matching: .contains, replies: [.fails("ROLLBACK", with: Self.failed)]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController(session: session)
        let undone = Undone(controller)
        #expect(await controller.begin(session: session))

        #expect(await !controller.rollback(session: session))
        // Arrives after the change made by the ROLLBACK.
        SessionStateTracker.shared.announceUndone(sessionID: session.id)
        await undone.wait()

        #expect(!controller.isActive)
        #expect(controller.lastError == Self.failed.localizedDescription)
    }

    /// A script that failed after its BEGIN leaves a transaction the tracker
    /// does not know of, and its COMMIT undoes the edits applied since alike.
    @Test(arguments: [true, false])
    func aTypedCommitTellsTheGrids(isTracked: Bool) async throws {
        let session = session(on: RecordedConnection(matching: .contains, replies: [Self.rolledBack]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController(session: session)
        let undone = Undone(controller)
        if isTracked { try await execute("BEGIN", on: session) }
        #expect(controller.isActive == isTracked)

        await #expect(throws: DriverError.self) { try await execute("COMMIT", on: session) }

        #expect(!controller.isActive)
        await undone.wait()
    }

    /// The server opens the next transaction with AND CHAIN, whatever became
    /// of the one before it.
    @Test func aChainedCommitLeavesTheNextTransactionOpen() async throws {
        let session = session(on: RecordedConnection(matching: .contains, replies: [Self.rolledBack]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController(session: session)
        let undone = Undone(controller)
        try await execute("BEGIN", on: session)

        await #expect(throws: DriverError.self) { try await execute("COMMIT AND CHAIN", on: session) }

        await undone.wait()
        #expect(controller.isActive)
    }

    /// The transaction of a grid apply or an import is not the user's: its
    /// caller reports what failed, and nothing applied before it is undone.
    @Test func aScopesOwnTransactionTellsOnlyItsCaller() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.postgres), Self.rolledBack,
        ])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController(session: session)
        let undone = Undone(controller)

        await #expect(throws: DriverError.self) { try await TransactionScope.run(["INSERT 1"], on: session) }
        // Nothing is left to roll back.
        #expect(connection.statementsWithoutProbe == ["BEGIN", "INSERT 1", "COMMIT"])
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)

        await #expect(throws: DriverError.self) { try await execute("COMMIT", on: session) }
        await undone.wait()
        #expect(undone.count == 1)
    }

    /// SQLite, libSQL and SQL Server report whether a transaction is open, so
    /// one that an error ended is noticed at that error.
    @Test func aReportedEndAfterAnErrorTellsTheGrids() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("UPDATE", with: Self.failed)])
        let session = session(TestSQLDialect(), driver: .sqlite, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController(session: session)
        let undone = Undone(controller)
        await connection.reportServerTransactionState(.open)
        #expect(await controller.begin(session: session))

        await #expect(throws: DriverError.self) { try await execute("UPDATE t SET a = 1", on: session) }
        #expect(controller.isActive)
        await connection.reportServerTransactionState(.none)
        await #expect(throws: DriverError.self) { try await execute("UPDATE t SET a = 1", on: session) }

        #expect(!controller.isActive)
        await undone.wait()
        #expect(undone.count == 1)
    }

    /// A deadlock on MySQL undoes the edits applied earlier in the
    /// transaction as well, which the scope finds out by its savepoint.
    @Test func editsThatLoseTheOpenTransactionTellTheGrids() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("UPDATE", with: Self.failed), .fails("ROLLBACK TO", with: Self.failed),
        ])
        let session = session(MySQLDialect(), driver: .mysql, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController(session: session)
        let undone = Undone(controller)
        #expect(await controller.begin(session: session))

        await #expect(throws: OpenTransactionLost.self) {
            try await TransactionScope.run(["UPDATE t SET a = 1"], on: session)
        }

        #expect(!controller.isActive)
        await undone.wait()
    }
}
