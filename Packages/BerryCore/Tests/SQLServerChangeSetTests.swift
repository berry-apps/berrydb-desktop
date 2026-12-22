import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Grid edits and a `TransactionScope` on a real SQL Server from
/// `BERRYDB_TEST_SQLSERVER`. `SQLServerAppTransactionTests` covers what each
/// app path leaves after a failure; these tests cover the statements T-SQL
/// spells differently: `BEGIN TRANSACTION`, a savepoint set with
/// `SAVE TRANSACTION`, and what `XACT_STATE()` tells after an error.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server change set and transaction scope", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerChangeSetTests {
    /// Runs `body` with a session and a table
    /// `(id INT PRIMARY KEY, v NVARCHAR(50) NULL)` of its own. `NULL` is
    /// spelled out because a DB-Library session leaves `ANSI_NULL_DFLT_ON` off
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-ansi-null-dflt-on-transact-sql):
    /// on the SQL Server of `Tests/docker/compose.yml` the column refused
    /// NULL without it, and every INSERT of `id` alone failed.
    private func withTable(_ body: (Session, String) async throws -> Void) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let server = try #require(TestServer.sqlServer)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .sqlserver, name: "change-set", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let table = "berry_repro_\(UUID().uuidString.prefix(8).lowercased())"
        // Held until the table is dropped.
        var failure: (any Error)?
        do {
            _ = try await rows("CREATE TABLE \(table) (id INT PRIMARY KEY, v NVARCHAR(50) NULL)", on: session)
            try await body(session, table)
        } catch {
            failure = error
        }
        _ = try? await rows("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION", on: session)
        _ = try? await rows("DROP TABLE IF EXISTS \(table)", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    private func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    @Test func changeSetAppliesInTransaction() async throws {
        try await withTable { session, table in
            var changes = ChangeSet(table: TableRef(name: table), pkColumns: ["id"])
            changes.stageInsert(values: ["id": .int(1), "v": .text("one")])

            let applied = try await changes.apply(on: session)

            #expect(applied == 1)
            #expect(try await rows("SELECT id, v FROM \(table)", on: session) == [[.int(1), .text("one")]])
            #expect(try await rows("SELECT @@TRANCOUNT", on: session) == [[.int(0)]])
        }
    }

    /// The duplicate key leaves the transaction usable, so the savepoint
    /// undoes that statement alone and the rest is saved.
    @Test func continueOnErrorUndoesOnlyTheFailedStatement() async throws {
        try await withTable { session, table in
            let options = TransactionScope.Options(continueOnError: true, recordHistory: false)

            let outcome = try await TransactionScope.run(on: session, options: options) { runner in
                for (offset, id) in [1, 1, 2].enumerated() {
                    try await runner.run("INSERT INTO \(table) (id) VALUES (\(id))", line: offset + 1)
                }
                return (0, .commit)
            }

            #expect(outcome.failures.map(\.line) == [2])
            #expect(outcome.isAtomic)
            #expect(outcome.kept == 2)
            #expect(try await rows("SELECT id FROM \(table) ORDER BY id", on: session) == [[.int(1)], [.int(2)]])
            #expect(try await rows("SELECT @@TRANCOUNT", on: session) == [[.int(0)]])
        }
    }

    /// With `XACT_ABORT ON` any error rolls the transaction back
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql).
    /// The run stops there: the statements after it would each be saved.
    @Test func continueOnErrorStopsWhenTheErrorEndedTheTransaction() async throws {
        try await withTable { session, table in
            _ = try await rows("SET XACT_ABORT ON", on: session)
            let options = TransactionScope.Options(continueOnError: true, recordHistory: false)

            let ended = await #expect(throws: TransactionEndedByServer.self) {
                try await TransactionScope.run(on: session, options: options) { runner in
                    for id in [1, 1, 2] { try await runner.run("INSERT INTO \(table) (id) VALUES (\(id))") }
                    return (0, .commit)
                }
            }

            // Any error ends the transaction here, so the test holds only
            // when the first INSERT ran and the second one is what failed.
            #expect(ended?.cause.localizedDescription.contains("duplicate key") == true)
            #expect(try await rows("SELECT id FROM \(table)", on: session) == [])
            #expect(try await rows("SELECT @@TRANCOUNT", on: session) == [[.int(0)]])
            #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
        }
    }
}
