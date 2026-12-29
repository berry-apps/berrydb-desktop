import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

extension TransactionScope {
    /// Approves `statements` once, as the user would, and runs them.
    static func runApprovedDrops(_ statements: [String], on session: Session) async throws {
        struct Approve: WritePrompter {
            func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }
        }
        let authorization = try #require(await QueryService.authorize(statements, on: session, presenter: Approve()))
        defer { authorization.finish() }
        try await runDrops(statements, on: session, authorization: authorization)
    }
}

/// What the sidebar's Drop and Truncate and the Users screen's Drop send on
/// each engine, on a recorded connection. The servers' side is checked by
/// `PostgresTransactionScopeTests`, `MySQLTransactionScopeTests` and
/// `SQLServerTransactionScopeTests`.
@Suite("Drops in a transaction scope")
struct TransactionScopeDropsTests {
    private static let refused = DriverError.queryFailed(message: "refused", code: nil)

    /// Runs `body` on a production session, where every drop needs the
    /// approval it is given: a statement that approval does not cover is
    /// refused, since no prompter is installed for it.
    private func withSession(
        _ driver: DriverID, _ dialect: any SQLDialect, on connection: RecordedConnection,
        isolation: isolated (any Actor)? = #isolation, _ body: (Session) async throws -> Void
    ) async throws {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: true,
            config: ConnectionConfig(driver: driver, name: "recorded", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await body(session)
    }

    // MARK: No transaction open

    /// One statement gains nothing from a transaction of its own, and some
    /// cannot run in one.
    @Test func oneDropOpensNoTransaction() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        try await withSession(.postgres, PostgresDialect(), on: connection) { session in
            try await TransactionScope.runApprovedDrops(["DROP TABLE a"], on: session)
        }
        #expect(connection.statementsWithoutProbe == ["DROP TABLE a"])
    }

    @Test(arguments: [DriverID.postgres, .sqlite, .sqlserver])
    func severalDropsAreUndoneTogether(driver: DriverID) async throws {
        let dialects: [DriverID: any SQLDialect] = [
            .postgres: PostgresDialect(), .sqlite: SQLiteDialect(), .sqlserver: SQLServerDialect(),
        ]
        let dialect = try #require(dialects[driver])
        let transactions = dialect.transactions
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(transactions), .fails("DROP TABLE b", with: Self.refused),
        ])
        try await withSession(driver, dialect, on: connection) { session in
            await #expect(throws: DriverError.self) {
                try await TransactionScope.runApprovedDrops(["DROP TABLE a", "DROP TABLE b", "DROP TABLE c"], on: session)
            }
        }
        let questions = [transactions.stateQuery, transactions.objectsDroppedOnlyAloneQuery]
        #expect(connection.statementsWithoutProbe.filter { !questions.contains($0) } == [
            transactions.beginWriting ?? transactions.begin, "DROP TABLE a", "DROP TABLE b", transactions.rollback,
        ])
    }

    /// Inside a transaction of their own the server would refuse one of them.
    @Test func sqlServerDropsMemoryOptimizedObjectsOneByOne() async throws {
        let query = try #require(TransactionDialect.transactSQL.objectsDroppedOnlyAloneQuery)
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.transactSQL), .rows("is_memory_optimized", columns: [""], rows: [[.int(1)]]),
        ])
        try await withSession(.sqlserver, SQLServerDialect(), on: connection) { session in
            try await TransactionScope.runApprovedDrops(["DROP TABLE a", "DROP TABLE b"], on: session)
        }
        #expect(connection.statementsWithoutProbe == [query, "DROP TABLE a", "DROP TABLE b"])
    }

    /// Each drop is saved by itself, so the ones before the failure stay and
    /// the error names them.
    @Test func mysqlReportsTheDropsThatStay() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.mysql), .fails("DROP TABLE b", with: Self.refused),
        ])
        try await withSession(.mysql, MySQLDialect(), on: connection) { session in
            let error = try await #require(throws: PartialApplyError.self) {
                try await TransactionScope.runApprovedDrops(["DROP TABLE a", "DROP TABLE b", "DROP TABLE c"], on: session)
            }
            #expect(error.applied == ["DROP TABLE a"])
            #expect(error.failedStatement == "DROP TABLE b")
            #expect(error.notRun == ["DROP TABLE c"])
        }
        #expect(connection.statementsWithoutProbe == ["DROP TABLE a", "DROP TABLE b"])
    }

    // MARK: In a transaction that is open

    @Test func aDropJoinsAnOpenTransaction() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("DROP TABLE a", with: Self.refused)])
        try await withSession(.postgres, PostgresDialect(), on: connection) { session in
            await #expect(throws: DriverError.self) { try await TransactionScope.runApprovedDrops(["DROP TABLE a"], on: session) }
        }
        #expect(connection.statements == [
            "SAVEPOINT berrydb_apply_1", "DROP TABLE a",
            "ROLLBACK TO SAVEPOINT berrydb_apply_1", "RELEASE SAVEPOINT berrydb_apply_1",
        ])
    }

    /// Emptying a table is no schema change on SQLite, and joins as well.
    @Test func sqliteTruncateJoinsAnOpenTransaction() async throws {
        let connection = RecordedConnection(matching: .contains)
        await connection.reportServerTransactionState(.open)
        try await withSession(.sqlite, SQLiteDialect(), on: connection) { session in
            try await TransactionScope.runApprovedDrops([session.dialect.truncateSQL(TableRef(name: "t"))], on: session)
        }
        #expect(connection.statements == [
            "SAVEPOINT berrydb_apply_1", "DELETE FROM \"t\";", "RELEASE SAVEPOINT berrydb_apply_1",
        ])
    }

    private static let mysqlStatements = [
        MySQLDialect().dropObjectSQL(kind: .table, ref: TableRef(database: "shop", name: "t")),
        MySQLDialect().truncateSQL(TableRef(database: "shop", name: "t")),
        MySQLDialect().dropUserSQL(username: "app", host: "%"),
    ].compactMap(\.self)

    /// Each of them commits the open transaction, whoever opened it.
    @MainActor
    @Test(arguments: mysqlStatements, [true, false])
    func mysqlRefusesADropInAnOpenTransaction(statement: String, isManual: Bool) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("@@autocommit", columns: ["@@autocommit"], rows: [[.int(1)]]),
        ])
        try await withSession(.mysql, MySQLDialect(), on: connection) { session in
            if isManual {
                #expect(await TransactionController(session: session).begin(session: session))
            } else {
                for try await _ in QueryService.execute("START TRANSACTION", on: session, recordHistory: false) {}
            }

            await #expect(throws: isManual ? OpenTransactionRefusal.schemaChange : .openedElsewhere) {
                try await TransactionScope.runApprovedDrops([statement], on: session)
            }

            #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
        }
        #expect(!connection.statements.contains(statement))
    }
}
