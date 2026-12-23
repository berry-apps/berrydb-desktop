import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// What the app applies while the user's transaction is open, on every server
/// of `TestServer.sqlServerFamily`.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server transaction scope", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerTransactionScopeTests {
    private struct Fixture: Sendable {
        let session: Session
        let observer: Session
        let table: String

        @discardableResult
        func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
            try await SQLServerAppTransaction.rows(sql, on: session)
        }

        func transactionCount() async throws -> Int {
            try await SQLServerAppTransaction.count("SELECT @@TRANCOUNT", on: session)
        }

        /// Read after the transaction has ended, since its locks hold back a
        /// reader on another session.
        func savedIDs() async throws -> [[BerryValue]] {
            try await rows("SELECT id FROM \(table) ORDER BY id", on: observer)
        }

        func insert(_ ids: Int64...) async throws {
            var changes = ChangeSet(table: TableRef(name: table), pkColumns: ["id"])
            for id in ids { changes.stageInsert(values: ["id": .int(id)]) }
            try await changes.apply(on: session)
        }
    }

    /// Runs `body` with a table `(id INT PRIMARY KEY)` of its own.
    private func withTable(
        on server: TestServer, isolation: isolated (any Actor)? = #isolation,
        _ body: (Fixture) async throws -> Void
    ) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let config = ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let observer: Session
        do {
            observer = try await manager.open(config)
        } catch {
            await manager.close(session.id)
            throw error
        }
        let table = "berry_tx_\(UUID().uuidString.prefix(8).lowercased())"
        let fixture = Fixture(session: session, observer: observer, table: table)
        // Held until the table is dropped.
        var failure: (any Error)?
        do {
            try await fixture.rows("CREATE TABLE \(table) (id INT PRIMARY KEY)", on: session)
            try await body(fixture)
        } catch {
            failure = error
        }
        _ = try? await fixture.rows("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION", on: session)
        _ = try? await fixture.rows("DROP TABLE IF EXISTS \(table)", on: session)
        await manager.close(observer.id)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aSavepointOutsideATransactionIsRefused(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            await #expect(throws: DriverError.self) {
                try await fixture.rows("SAVE TRANSACTION berry_probe", on: fixture.session)
            }
            let count = try await fixture.transactionCount()
            #expect(count == 0)
        }
    }

    /// The transaction count stays 1 through an apply and through one that
    /// fails, and the app still knows the transaction is open.
    @MainActor
    @Test(arguments: TestServer.sqlServerFamily, [true, false])
    func gridApplyInsideManualTransactionKeepsTrancount(server: TestServer, commits: Bool) async throws {
        try await withTable(on: server) { fixture in
            let transaction = TransactionController(session: fixture.session)
            #expect(await transaction.begin(session: fixture.session))
            try await fixture.rows("INSERT INTO \(fixture.table) VALUES (1)", on: fixture.session)

            try await fixture.insert(2)
            #expect(try await fixture.transactionCount() == 1)
            await #expect(throws: DriverError.self) { try await fixture.insert(3, 1) }
            #expect(try await fixture.transactionCount() == 1)
            #expect(SessionStateTracker.shared.state(for: fixture.session.id).hasOpenTransaction)
            #expect(transaction.isActive)

            if commits {
                #expect(await transaction.commit(session: fixture.session))
                #expect(try await fixture.savedIDs() == [[.int(1)], [.int(2)]])
            } else {
                #expect(await transaction.rollback(session: fixture.session))
                #expect(try await fixture.savedIDs() == [])
            }
        }
    }

    /// With XACT_ABORT on, an error rolls the whole transaction back
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql),
    /// and the user has to hear that their own rows went too.
    @MainActor
    @Test(arguments: TestServer.sqlServerFamily)
    func anErrorThatEndsTheTransactionIsReported(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await fixture.rows("SET XACT_ABORT ON", on: fixture.session)
            let transaction = TransactionController(session: fixture.session)
            #expect(await transaction.begin(session: fixture.session))
            try await fixture.rows("INSERT INTO \(fixture.table) VALUES (1)", on: fixture.session)

            await #expect(throws: OpenTransactionLost.self) { try await fixture.insert(2, 1) }

            #expect(!transaction.isActive)
            #expect(try await fixture.transactionCount() == 0)
            #expect(try await fixture.savedIDs() == [])
        }
    }

    /// The same for a statement typed in the editor. The server reports that
    /// the transaction is gone, so whatever still shows its changes is told
    /// at once, and a COMMIT after that is refused instead of saving nothing
    /// without a word.
    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: TestServer.sqlServerFamily)
    func aTypedStatementThatEndsTheTransactionTellsTheGrids(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let (undone, continuation) = AsyncStream<Void>.makeStream()
            try await fixture.rows("SET XACT_ABORT ON", on: fixture.session)
            let transaction = TransactionController(session: fixture.session)
            transaction.onRollback = { continuation.yield() }
            #expect(await transaction.begin(session: fixture.session))
            try await fixture.insert(1)

            await #expect(throws: DriverError.self) {
                try await fixture.rows("INSERT INTO \(fixture.table) VALUES (1)", on: fixture.session)
            }

            #expect(!transaction.isActive)
            var iterator = undone.makeAsyncIterator()
            await iterator.next()
            await #expect(throws: DriverError.self) {
                try await fixture.rows("COMMIT TRANSACTION", on: fixture.session)
            }
            #expect(try await fixture.savedIDs() == [])
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: TestServer.sqlServerFamily, [true, false])
    func aTypedRollbackTellsTheGrids(server: TestServer, toSavepoint: Bool) async throws {
        try await withTable(on: server) { fixture in
            let (undone, continuation) = AsyncStream<Void>.makeStream()
            let transaction = TransactionController(session: fixture.session)
            transaction.onRollback = { continuation.yield() }
            #expect(await transaction.begin(session: fixture.session))
            try await fixture.insert(1)
            try await fixture.rows("SAVE TRANSACTION berry_user", on: fixture.session)
            try await fixture.insert(2)

            try await fixture.rows(
                toSavepoint ? "ROLLBACK TRANSACTION berry_user" : "IF @@TRANCOUNT > 0 ROLLBACK", on: fixture.session
            )

            var iterator = undone.makeAsyncIterator()
            await iterator.next()
            #expect(transaction.isActive == toSavepoint)
            #expect(await transaction.commit(session: fixture.session))
            let saved: [[BerryValue]] = toSavepoint ? [[.int(1)]] : []
            #expect(try await fixture.savedIDs() == saved)
        }
    }
}
