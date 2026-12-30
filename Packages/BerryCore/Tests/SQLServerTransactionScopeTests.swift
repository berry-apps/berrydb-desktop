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

    /// The count before an import waits for a row that another session
    /// changes. Under XACT_ABORT it is not stopped, since the server would
    /// roll the transaction back with it.
    @Test(arguments: TestServer.sqlServerFamily, ["ON", "OFF"])
    func theTransactionSurvivesTheLimitOfACount(server: TestServer, abort: String) async throws {
        try await withTable(on: server) { fixture in
            let other = fixture.table + "_two"
            try await fixture.rows("CREATE TABLE \(other) (id INT); INSERT INTO \(other) VALUES (1)", on: fixture.observer)
            try await fixture.rows("BEGIN TRANSACTION; UPDATE \(other) SET id = 2", on: fixture.observer)
            for sql in ["SET XACT_ABORT \(abort)", "BEGIN TRANSACTION", "INSERT INTO \(fixture.table) VALUES (1)"] {
                try await fixture.rows(sql, on: fixture.session)
            }
            let counting = Task {
                try await QueryService.count(of: TableRef(name: other), on: fixture.session, within: .milliseconds(200))
            }
            let isBound = abort == "ON"
            if isBound {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                try await fixture.rows("ROLLBACK", on: fixture.observer)
            }
            let counted = try await within { try await counting.value }
            #expect(counted == (isBound ? 1 : nil))
            #expect(try await fixture.transactionCount() == 1)
            try await fixture.rows("COMMIT", on: fixture.session)
            if !isBound { try await fixture.rows("ROLLBACK", on: fixture.observer) }
            try await fixture.rows("DROP TABLE \(other)", on: fixture.observer)
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    /// A login is dropped inside the user's transaction and comes back with
    /// its rollback; without one the drop runs alone.
    @Test(arguments: TestServer.sqlServerFamily)
    func aLoginDropJoinsTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let login = fixture.table
            let drop = try #require(fixture.session.dialect.dropUserSQL(username: login, host: nil))
            let id = "SELECT CASE WHEN SUSER_ID('\(login)') IS NULL THEN 0 ELSE 1 END"
            try await fixture.rows("CREATE LOGIN [\(login)] WITH PASSWORD = 'Berry-\(UUID().uuidString)'", on: fixture.session)
            var failure: (any Error)?
            do {
                try await fixture.rows("BEGIN TRANSACTION", on: fixture.session)
                try await TransactionScope.runApprovedDrops([drop], on: fixture.session)
                #expect(try await fixture.transactionCount() == 1)
                try await fixture.rows("ROLLBACK TRANSACTION", on: fixture.session)
                #expect(try await fixture.rows(id, on: fixture.session) == [[.int(1)]])

                try await TransactionScope.runApprovedDrops([drop], on: fixture.session)
                #expect(try await fixture.rows(id, on: fixture.session) == [[.int(0)]])
            } catch {
                failure = error
            }
            _ = try? await fixture.rows("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION", on: fixture.session)
            _ = try? await fixture.rows("IF SUSER_ID('\(login)') IS NOT NULL DROP LOGIN [\(login)]", on: fixture.session)
            if let failure { throw failure }
        }
    }

    /// The second table is gone already, so the first one stays too, and the
    /// user's own row is kept.
    @Test(arguments: TestServer.sqlServerFamily, [true, false])
    func aFailedDropUndoesTheOnesBeforeIt(server: TestServer, isOpen: Bool) async throws {
        try await withTable(on: server) { fixture in
            let other = fixture.table + "_two"
            try await fixture.rows("CREATE TABLE \(other) (id INT)", on: fixture.session)
            if isOpen { try await fixture.rows("BEGIN TRANSACTION", on: fixture.session) }
            try await fixture.insert(1)

            await #expect(throws: DriverError.self) {
                try await TransactionScope.runApprovedDrops(
                    ["DROP TABLE [dbo].[\(other)];", "DROP TABLE [dbo].[\(fixture.table)_missing];"], on: fixture.session
                )
            }

            #expect(try await fixture.transactionCount() == (isOpen ? 1 : 0))
            if isOpen { try await fixture.rows("COMMIT TRANSACTION", on: fixture.session) }
            #expect(try await fixture.savedIDs() == [[.int(1)]])
            // Fails when the first drop was kept.
            try await fixture.rows("DROP TABLE \(other)", on: fixture.session)
        }
    }

    /// SQL Server drops a memory-optimized table and a natively compiled
    /// procedure in no user transaction
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/in-memory-oltp/transact-sql-constructs-not-supported-by-in-memory-oltp),
    /// so in a database that holds one the statements run one by one. Both
    /// need a database with a filegroup of their own.
    ///
    /// Not on SQL Server 2025: its amd64 image, emulated on an arm64 Mac,
    /// crashed in this test in 1 of 11 runs, with exit code 139 (SIGSEGV), a
    /// few seconds after the memory-optimized filegroup was created (observed
    /// with 17.0 CU11). Every later test on that server then failed as well.
    @Test(arguments: TestServer.sqlServerFamily.filter { $0.label != "BERRYDB_TEST_MSSQL2025" })
    func memoryOptimizedObjectsAreDropped(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let database = fixture.table + "_mem"
            var failure: (any Error)?
            do {
                for sql in [
                    "CREATE DATABASE \(database)",
                    "ALTER DATABASE \(database) ADD FILEGROUP mem CONTAINS MEMORY_OPTIMIZED_DATA",
                    "ALTER DATABASE \(database) ADD FILE (NAME = 'mem', FILENAME = '/var/opt/mssql/data/\(database)') TO FILEGROUP mem",
                    "USE \(database)",
                    "CREATE TABLE dbo.plain (id INT)",
                    "CREATE TABLE dbo.fast (id INT NOT NULL PRIMARY KEY NONCLUSTERED) WITH (MEMORY_OPTIMIZED = ON)",
                    """
                    CREATE PROCEDURE dbo.native WITH NATIVE_COMPILATION, SCHEMABINDING AS
                    BEGIN ATOMIC WITH (TRANSACTION ISOLATION LEVEL = SNAPSHOT, LANGUAGE = N'us_english') SELECT 1 END
                    """,
                ] {
                    try await fixture.rows(sql, on: fixture.session)
                }

                try await TransactionScope.runApprovedDrops(
                    ["DROP PROCEDURE dbo.native;", "DROP TABLE dbo.plain;", "DROP TABLE dbo.fast;"], on: fixture.session
                )

                let left = try await fixture.rows("SELECT name FROM sys.objects WHERE is_ms_shipped = 0", on: fixture.session)
                #expect(left == [])
                #expect(try await fixture.transactionCount() == 0)
            } catch {
                failure = error
            }
            for sql in [
                "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION", "USE \(server.database ?? "master")",
                "ALTER DATABASE \(database) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE \(database)",
            ] {
                _ = try? await fixture.rows(sql, on: fixture.session)
            }
            if let failure { throw failure }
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

    // MARK: Work that comes in while a scope runs

    @Test(arguments: TestServer.sqlServerFamily)
    func overlappingAppliesKeepTheirOwnResult(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await OverlappingApplies(session: fixture.session, observer: fixture.observer, table: fixture.table)
                .eachKeepsItsOwnResult()
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aStatementStaysOutOfTheTransactionOfAnApply(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await OverlappingApplies(session: fixture.session, observer: fixture.observer, table: fixture.table)
                .aStatementStaysOutOfTheirTransaction()
        }
    }
}
