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
@Suite("Transactions the server ends unannounced", .timeLimit(.minutes(1)))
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
