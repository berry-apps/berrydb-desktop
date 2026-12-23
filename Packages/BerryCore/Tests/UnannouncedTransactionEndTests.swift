import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// A server can end the user's transaction at a statement whose words do not
/// say so, and a statement typed in the editor can undo what grids show. The
/// connections here are scripted, so what a real server does is checked by
/// `PostgresTransactionScopeTests`, `MySQLTransactionScopeTests` and
/// `SQLServerTransactionScopeTests`.
@Suite("Transactions the server ends unannounced", .timeLimit(.minutes(3)))
@MainActor
struct UnannouncedTransactionEndTests {
    private struct Fixture {
        let connection: RecordedConnection
        let session: Session
        let controller: TransactionController
        /// One element for each call of `onRollback`.
        let undone: AsyncStream<Void>

        func execute(_ sql: String) async throws {
            for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
        }

        func waitUntilUndone() async {
            var iterator = undone.makeAsyncIterator()
            await iterator.next()
        }

        var isOpen: Bool { SessionStateTracker.shared.state(for: session.id).hasOpenTransaction }
    }

    private static let refused = DriverError.queryFailed(message: "refused", code: nil)

    /// `failing` are parts of the statements the server refuses.
    private func fixture(_ driver: DriverID, failing: [String] = []) -> Fixture {
        let dialect: any SQLDialect = switch driver {
        case .postgres: PostgresDialect()
        case .mysql: MySQLDialect()
        case .sqlserver: SQLServerDialect()
        default: SQLiteDialect()
        }
        let connection = RecordedConnection(
            matching: .contains, replies: failing.map { .fails($0, with: Self.refused) }
        )
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        let controller = TransactionController(session: session)
        let (undone, continuation) = AsyncStream<Void>.makeStream()
        controller.onRollback = { continuation.yield() }
        return Fixture(connection: connection, session: session, controller: controller, undone: undone)
    }

    // MARK: A refused COMMIT

    /// Were the transaction still shown as open, the next run would send no
    /// BEGIN and be saved at once while Rollback is offered.
    @Test(arguments: [DriverID.postgres, .mysql])
    func aRefusedCommitThatEndedTheTransactionOpensANewOne(driver: DriverID) async throws {
        let fixture = fixture(driver, failing: ["COMMIT"])
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
        let begin = try #require(fixture.session.dialect.transactions.begin)
        fixture.controller.autoCommit = false
        #expect(await fixture.controller.beginIfNeeded(session: fixture.session))
        await fixture.connection.reportProbedTransactionState(.none)

        #expect(await !fixture.controller.commit(session: fixture.session))

        #expect(!fixture.controller.isActive)
        #expect(fixture.controller.lastError == Self.refused.localizedDescription)
        await fixture.waitUntilUndone()
        #expect(fixture.controller.lastError != nil)
        #expect(await fixture.controller.beginIfNeeded(session: fixture.session))
        #expect(fixture.connection.statements == [begin, "COMMIT", begin])
        #expect(fixture.connection.transactionStateProbes == 1)
    }

    @Test(arguments: ["COMMIT", "END", "COMMIT AND CHAIN", "PREPARE TRANSACTION 'a'"])
    func aTypedCommitFollowsTheServer(statement: String) async throws {
        for state in [ServerTransactionState.none, .open, .unknown] {
            let fixture = fixture(.postgres, failing: [statement])
            defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
            try await fixture.execute("BEGIN")
            await fixture.connection.reportProbedTransactionState(state)

            await #expect(throws: DriverError.self) { try await fixture.execute(statement) }

            #expect(fixture.isOpen == (state != .none), "\(state)")
            if state == .none { await fixture.waitUntilUndone() }
        }
    }

    /// A ROLLBACK that fails with nothing left to roll back undid the edits
    /// as well, and one the server still has open stays.
    @Test func aRefusedRollbackFollowsTheServer() async throws {
        for state in [ServerTransactionState.none, .open, .unknown] {
            let fixture = fixture(.postgres, failing: ["ROLLBACK"])
            defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
            #expect(await fixture.controller.begin(session: fixture.session))
            await fixture.connection.reportProbedTransactionState(state)

            #expect(await !fixture.controller.rollback(session: fixture.session))

            #expect(fixture.controller.isActive == (state == .open), "\(state)")
            if state != .open { await fixture.waitUntilUndone() }
        }
    }

    // MARK: MySQL

    /// A deadlock rolls the whole transaction back at an ordinary statement.
    @Test func aFailedStatementOnMySQLFollowsTheServer() async throws {
        let fixture = fixture(.mysql, failing: ["UPDATE"])
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
        #expect(await fixture.controller.begin(session: fixture.session))

        await fixture.connection.reportProbedTransactionState(.open)
        await #expect(throws: DriverError.self) { try await fixture.execute("UPDATE t SET a = 1") }
        #expect(fixture.controller.isActive)
        await fixture.connection.reportProbedTransactionState(.none)
        await #expect(throws: DriverError.self) { try await fixture.execute("UPDATE t SET a = 1") }

        #expect(!fixture.controller.isActive)
        await fixture.waitUntilUndone()
    }

    /// A schema change saves the transaction, so there is nothing left to
    /// roll back.
    @Test(arguments: ["CREATE TABLE u (id INT)", "TRUNCATE TABLE t", "CALL p()"])
    func aStatementThatCommitsImplicitlyEndsTheTransaction(statement: String) async throws {
        let fixture = fixture(.mysql)
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
        #expect(await fixture.controller.begin(session: fixture.session))
        await fixture.connection.reportProbedTransactionState(.none)

        try await fixture.execute(statement)

        #expect(!fixture.controller.isActive)
        #expect(fixture.connection.transactionStateProbes == 1)
    }

    // MARK: What asking costs

    /// A probe sends statements, so none runs where the answer is known.
    @Test func ordinaryStatementsAskNothing() async throws {
        for driver in [DriverID.postgres, .mysql] {
            let fixture = fixture(driver, failing: ["FAIL"])
            defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
            let begin = try #require(fixture.session.dialect.transactions.begin)
            // No transaction is open, so a failure ends none.
            for sql in ["FAIL", "COMMIT FAIL"] {
                await #expect(throws: DriverError.self) { try await fixture.execute(sql) }
            }
            try await fixture.execute("CREATE TABLE t (id INT)")
            fixture.controller.autoCommit = false
            for sql in ["INSERT INTO t VALUES (1)", "SELECT 1", "SAVEPOINT a", "ROLLBACK TO SAVEPOINT a"] {
                #expect(await fixture.controller.beginIfNeeded(session: fixture.session))
                try await fixture.execute(sql)
            }
            #expect(await fixture.controller.commit(session: fixture.session))
            for sql in [begin, "ROLLBACK", begin, "COMMIT"] { try await fixture.execute(sql) }

            #expect(fixture.connection.transactionStateProbes == 0, "\(driver)")
        }
    }

    /// Any other error leaves a PostgreSQL transaction open.
    @Test func anOrdinaryFailureOnPostgresAsksNothing() async throws {
        let fixture = fixture(.postgres, failing: ["FAIL"])
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
        try await fixture.execute("BEGIN")

        await #expect(throws: DriverError.self) { try await fixture.execute("SELECT FAIL") }

        #expect(fixture.isOpen)
        #expect(fixture.connection.transactionStateProbes == 0)
    }

    /// A scope finds out with its own savepoint what became of the
    /// transaction it opened or joined.
    @Test func aScopeAsksForItself() async throws {
        let joined = fixture(.mysql, failing: ["UPDATE"])
        defer { SessionStateTracker.shared.forget(sessionID: joined.session.id) }
        #expect(await joined.controller.begin(session: joined.session))
        await #expect(throws: DriverError.self) {
            try await TransactionScope.run(["UPDATE t SET a = 1"], on: joined.session)
        }
        #expect(joined.connection.transactionStateProbes == 0)
        #expect(joined.controller.isActive)

        let own = fixture(.mysql, failing: ["RELEASE SAVEPOINT berrydb_apply_", "UPDATE"])
        defer { SessionStateTracker.shared.forget(sessionID: own.session.id) }
        await #expect(throws: DriverError.self) {
            try await TransactionScope.run(["UPDATE t SET a = 1"], on: own.session)
        }
        #expect(own.connection.transactionStateProbes == 0)
        #expect(!own.isOpen)
    }

    // MARK: A ROLLBACK typed in the editor

    /// Grids show the edits that were applied in the transaction, whoever
    /// rolls it back.
    @Test(arguments: [
        (DriverID.postgres, "ROLLBACK", false), (.postgres, "ABORT", false), (.postgres, "ROLLBACK AND CHAIN", true),
        (.postgres, "ROLLBACK TO SAVEPOINT a", true), (.mysql, "/* undo */ rollback;", false),
        (.mysql, "ROLLBACK WORK TO a", true), (.sqlite, "ROLLBACK TRANSACTION TO a", true),
        (.libsql, "ROLLBACK", false), (.sqlserver, "ROLLBACK TRAN", false), (.sqlserver, "SELECT 1 ROLLBACK", false),
        (.sqlserver, "SAVE TRAN a ROLLBACK TRAN a", true),
        (.sqlserver, "IF @@ERROR <> 0 ROLLBACK", true),
    ])
    func aTypedRollbackTellsTheGrids(driver: DriverID, statement: String, staysOpen: Bool) async throws {
        let fixture = fixture(driver)
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
        #expect(await fixture.controller.begin(session: fixture.session))

        try await fixture.execute(statement)

        await fixture.waitUntilUndone()
        #expect(fixture.controller.isActive == staysOpen)
    }

    // MARK: Executable comments

    /// Every supported server runs a comment for a version this old, so the
    /// text says what happened and nothing has to be asked.
    @Test(arguments: [
        ("/*!50100 ROLLBACK */", false, 1), ("/*! ROLLBACK */", false, 1), ("/*!50100 ROLLBACK */ -- done", false, 1),
        ("/*!50100 ROLLBACK TO a */", true, 1), ("ROLLBACK /*!50100 TO a */", true, 1), ("/*!50100 COMMIT */", false, 0),
        ("/*!50100 SELECT 1 */ COMMIT", true, 0), ("/*!50100 SELECT 1 */ ROLLBACK", true, 0),
    ])
    func aCommandInACommentEveryServerRuns(statement: String, staysOpen: Bool, undone: Int) async throws {
        let fixture = fixture(.mysql)
        let id = fixture.session.id
        defer { SessionStateTracker.shared.forget(sessionID: id) }
        let calls = Calls()
        let observation = SessionStateTracker.shared.observe(sessionID: id) { if case .undone = $0 { calls.add() } }
        #expect(await fixture.controller.begin(session: fixture.session))

        try await fixture.execute(statement)

        #expect(fixture.controller.isActive == staysOpen)
        #expect(calls.count == undone)
        #expect(SessionStateTracker.shared.undoneCount(for: id) == 0)
        #expect(fixture.connection.transactionStateProbes == 0)
        withExtendedLifetime(observation) {}
    }

    @Test(arguments: ["/*!50100 START TRANSACTION */", "/*!50100 BEGIN */", "/*! START */ TRANSACTION"])
    func aTransactionOpenedInACommentIsShown(statement: String) async throws {
        let fixture = fixture(.mysql)
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }

        try await fixture.execute(statement)

        #expect(fixture.controller.isActive)
        #expect(fixture.connection.transactionStateProbes == 0)
    }

    /// Some servers skip the comment, so only the server knows which of two
    /// statements it ran. No reading of the last text shows its ROLLBACK.
    @Test(arguments: [
        ("/*!80000 ROLLBACK */", ServerTransactionState.none, 1), ("/*!80000 ROLLBACK */", .open, 0),
        ("/*!80000 SELECT 1 */ COMMIT", .none, 0), ("/*!80000 SELECT 1 */ COMMIT", .open, 0),
        ("/*M!100100 SELECT 1 */ ROLLBACK", .none, 1), ("/*M!100100 SELECT 1 */ ROLLBACK", .open, 0),
        ("ROLLBACK /*!80000 TO a */", .none, 1), ("ROLLBACK /*!80000 TO a */", .open, 1),
        ("/*!999999 SELECT 1 */ COMMIT", .unknown, 0),
        ("/*!999999 SHOW '/*' */ SELECT ' */ ROLLBACK -- '", .none, 1),
    ])
    func aCommandInACommentSomeServersSkipIsAskedAbout(
        statement: String, answer: ServerTransactionState, undone: Int
    ) async throws {
        let fixture = fixture(.mysql)
        let id = fixture.session.id
        defer { SessionStateTracker.shared.forget(sessionID: id) }
        let calls = Calls()
        // What a grid reads again depends on whether the transaction is
        // still open when it is told.
        let wasOpen = Calls()
        let observation = SessionStateTracker.shared.observe(sessionID: id) { change in
            guard case .undone = change else { return }
            calls.add()
            if SessionStateTracker.shared.state(for: id).hasOpenTransaction { wasOpen.add() }
        }
        #expect(await fixture.controller.begin(session: fixture.session))
        await fixture.connection.reportProbedTransactionState(answer)

        try await fixture.execute(statement)

        #expect(fixture.controller.isActive == (answer != .none))
        #expect(calls.count == undone)
        #expect(wasOpen.count == (answer == .none ? 0 : undone))
        #expect(SessionStateTracker.shared.undoneCount(for: id) == 0)
        #expect(fixture.connection.transactionStateProbes == 1)
        withExtendedLifetime(observation) {}
    }

    /// With autocommit off the server opens the next transaction at once, so
    /// an open one does not say that the ROLLBACK was skipped.
    @Test func aRollbackWithAutocommitOffIsAnnouncedWhateverTheAnswer() async throws {
        let fixture = fixture(.mysql)
        let id = fixture.session.id
        defer { SessionStateTracker.shared.forget(sessionID: id) }
        let calls = Calls()
        let observation = SessionStateTracker.shared.observe(sessionID: id) { if case .undone = $0 { calls.add() } }
        try await fixture.execute("SET autocommit = 0")
        await fixture.connection.reportProbedTransactionState(.open)

        try await fixture.execute("/*!80000 SELECT 1 */ ROLLBACK")

        #expect(calls.count == 1)
        #expect(SessionStateTracker.shared.state(for: id).isAutocommitOff)
        withExtendedLifetime(observation) {}
    }

    /// No transaction was open, so the answer also says whether the comment
    /// was run. With autocommit off the server always reports one.
    @Test(arguments: ["/*!80000 START TRANSACTION */", "/*!80000 SET autocommit = 0 */"])
    func aTransactionSomeServersOpenIsAskedAbout(statement: String) async throws {
        for answer in [ServerTransactionState.none, .open, .unknown] {
            let fixture = fixture(.mysql)
            defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
            await fixture.connection.reportProbedTransactionState(answer)

            try await fixture.execute(statement)

            #expect(fixture.isOpen == (answer == .open), "\(answer)")
            if answer != .unknown {
                let isOff = SessionStateTracker.shared.state(for: fixture.session.id).isAutocommitOff
                let expected = answer == .open && statement.contains("autocommit")
                #expect(isOff == expected, "\(answer)")
            }
            #expect(fixture.connection.transactionStateProbes == 1, "\(answer)")
        }
    }

    /// MariaDB's `BEGIN NOT ATOMIC` runs the statements up to its END
    /// (https://mariadb.com/kb/en/begin-end/) and opens no transaction.
    @Test(arguments: [
        ("/*! BEGIN NOT ATOMIC SET @a = 1; END */", 0), ("BEGIN /*M!100100 NOT ATOMIC */ SET @a = 1; END", 0),
        ("/*!50100 BEGIN NOT ATOMIC ROLLBACK; END */", 1),
    ])
    func aCompoundStatementInACommentIsAskedAbout(statement: String, undone: Int) async throws {
        let fixture = fixture(.mysql)
        let id = fixture.session.id
        defer { SessionStateTracker.shared.forget(sessionID: id) }
        let calls = Calls()
        let observation = SessionStateTracker.shared.observe(sessionID: id) { if case .undone = $0 { calls.add() } }
        await fixture.connection.reportProbedTransactionState(.none)

        try await fixture.execute(statement)

        #expect(!fixture.isOpen)
        #expect(calls.count == undone)
        #expect(fixture.connection.transactionStateProbes == 1)
        withExtendedLifetime(observation) {}
    }

    /// A grid reads its table again when it is told, with the user's filter
    /// in the statement. Were that read announced too, it would not end.
    @Test func aReadNoReadingProvesAnnouncesNothing() async throws {
        let fixture = fixture(.mysql)
        let id = fixture.session.id
        defer { SessionStateTracker.shared.forget(sessionID: id) }
        let calls = Calls()
        let observation = SessionStateTracker.shared.observe(sessionID: id) { if case .undone = $0 { calls.add() } }
        #expect(await fixture.controller.begin(session: fixture.session))
        await fixture.connection.reportProbedTransactionState(.open)

        try await fixture.execute("SELECT * FROM t WHERE a = 1 /*!80000 AND b = '/*' */")

        #expect(fixture.controller.isActive)
        #expect(calls.count == 0)
        withExtendedLifetime(observation) {}
    }

    /// Dumps hold thousands of such comments, and in none of these does it
    /// matter to the transaction whether the server runs one.
    @Test(arguments: [
        "/*!40101 SET NAMES utf8 */", "/*!80000 SET @a = 1 */", "/*M!100616 SET NOTE_VERBOSITY=@OLD_NOTE_VERBOSITY */",
        "INSERT /*!80000 IGNORE */ INTO t VALUES (1)", "SELECT /*!80000 a, */ b FROM t", "/*!50100 USE shop */",
        "/*!80000 USE shop */", "SELECT '/*!80000 ROLLBACK */'", "INSERT INTO t VALUES ('/*!50100 COMMIT */')",
        "/* a */ SELECT 1", "SELECT 1 /* /*!80000 ROLLBACK */",
    ])
    func aCommentThatChangesNoTransactionAsksNothing(statement: String) async throws {
        let fixture = fixture(.mysql)
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
        #expect(await fixture.controller.begin(session: fixture.session))

        try await fixture.execute(statement)

        #expect(fixture.controller.isActive)
        #expect(fixture.connection.transactionStateProbes == 0)
    }

    /// The scope finds out itself what became of its transaction.
    @Test func aScopeAsksNothingAboutACommentItRuns() async throws {
        let fixture = fixture(.mysql, failing: ["RELEASE SAVEPOINT berrydb_apply_"])
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }

        try await TransactionScope.run(["SELECT 1 /*!80000 a ; b */"], on: fixture.session)

        #expect(fixture.connection.transactionStateProbes == 0)
        #expect(!fixture.isOpen)
    }

    /// A scope that undoes its own statements takes nothing back that a grid
    /// shows as applied, whether the transaction is its own or the user's.
    @Test func whatAScopeUndoesTellsNoGrid() async throws {
        let fixture = fixture(.postgres, failing: ["FAIL"])
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
        let calls = Calls()
        let observation = SessionStateTracker.shared.observe(sessionID: fixture.session.id) { change in
            if case .undone = change { calls.add() }
        }
        #expect(await fixture.controller.begin(session: fixture.session))
        await #expect(throws: DriverError.self) { try await TransactionScope.run(["FAIL"], on: fixture.session) }
        #expect(fixture.connection.statements.contains { $0.hasPrefix("ROLLBACK TO") })
        #expect(calls.count == 0)
        #expect(await fixture.controller.commit(session: fixture.session))

        let own = self.fixture(.postgres, failing: ["SAVEPOINT berrydb_apply_", "FAIL"])
        defer { SessionStateTracker.shared.forget(sessionID: own.session.id) }
        let ownObservation = SessionStateTracker.shared.observe(sessionID: own.session.id) { change in
            if case .undone = change { calls.add() }
        }
        await #expect(throws: DriverError.self) { try await TransactionScope.run(["FAIL"], on: own.session) }
        #expect(own.connection.statementsWithoutProbe == ["BEGIN", "FAIL", "ROLLBACK"])
        #expect(calls.count == 0)
        withExtendedLifetime((observation, ownObservation)) {}
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        var count: Int { lock.withLock { calls } }
        func add() { lock.withLock { calls += 1 } }
    }

    // MARK: PREPARE TRANSACTION

    /// The transaction leaves the session, and its rows are seen by nobody
    /// until COMMIT PREPARED.
    @Test(arguments: ["PREPARE TRANSACTION 'a'", "prepare transaction $$a$$;", "PREPARE TRANSACTION E'a'"])
    func aPreparedTransactionLeavesTheSession(statement: String) async throws {
        let fixture = fixture(.postgres)
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
        #expect(await fixture.controller.begin(session: fixture.session))

        try await fixture.execute(statement)

        #expect(!fixture.controller.isActive)
        #expect(!SessionStateTracker.shared.state(for: fixture.session.id).hasSessionLocalState)
        await fixture.waitUntilUndone()
    }

    /// `transaction` is also a valid name for a prepared statement, which
    /// belongs to the session and leaves its transaction open.
    @Test(arguments: [
        (DriverID.postgres, "PREPARE transaction AS SELECT 1"),
        (.postgres, "PREPARE transaction (int, int, int, int, int) AS SELECT 1"),
        (.mysql, "PREPARE transaction FROM 'SELECT 1'"),
    ])
    func aPreparedStatementOfThatNameEndsNothing(driver: DriverID, statement: String) async throws {
        let fixture = fixture(driver)
        defer { SessionStateTracker.shared.forget(sessionID: fixture.session.id) }
        await fixture.connection.reportProbedTransactionState(.open)
        #expect(await fixture.controller.begin(session: fixture.session))

        try await fixture.execute(statement)

        #expect(fixture.controller.isActive)
        #expect(SessionStateTracker.shared.state(for: fixture.session.id).hasSessionLocalState)
    }
}
