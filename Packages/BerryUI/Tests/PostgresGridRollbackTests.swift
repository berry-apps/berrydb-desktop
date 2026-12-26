import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// A grid reads its table again by itself after a rollback. On PostgreSQL a
/// statement that fails leaves the open transaction only able to roll back
/// (https://www.postgresql.org/docs/current/tutorial-transactions.html), so
/// that read must not cost the user the work a ROLLBACK TO SAVEPOINT kept.
///
/// The time limit is for a test that hangs. Three minutes: on a machine
/// busy with other builds, the one minute it had before failed tests that
/// were only slow.
@MainActor
@Suite("Grid after a rollback on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty), .timeLimit(.minutes(5)))
struct PostgresGridRollbackTests {
    private struct Fixture {
        let session: Session
        let transaction: TransactionController
        /// Not created yet; the row `(1, one)` belongs in it.
        let table: String

        func run(_ sql: String) async throws {
            for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
        }

        func createTable() async throws {
            try await run("CREATE TABLE \(table) (id INT PRIMARY KEY, name TEXT)")
            try await run("INSERT INTO \(table) VALUES (1, 'one')")
        }
    }

    private func withSession(on server: TestServer, _ body: (Fixture) async throws -> Void) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .postgres, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let fixture = Fixture(
            session: session, transaction: TransactionController(session: session),
            table: "berry_grid_\(UUID().uuidString.prefix(8).lowercased())"
        )
        var failure: (any Error)?
        do { try await body(fixture) } catch { failure = error }
        try? await fixture.run("ROLLBACK")
        try? await fixture.run("DROP TABLE IF EXISTS \(fixture.table)")
        await manager.close(session.id)
        if let failure { throw failure }
    }

    /// Opens the table in a grid that is told of each rollback, as the
    /// workspace tells it.
    private func openGrid(_ fixture: Fixture) async throws -> TableTabState {
        let session = fixture.session
        let grid = TableTabState(object: SchemaObject(kind: .table, name: fixture.table, database: "public"))
        fixture.transaction.onRollback = { [weak grid] in grid?.transactionRolledBack(session: session) }
        grid.load(session: session, catalog: SchemaCatalog(session: session))
        while !grid.detailLoaded { try await Task.sleep(for: .milliseconds(5)) }
        return grid
    }

    private func apply(_ name: String, in grid: TableTabState, _ fixture: Fixture) async {
        grid.stageEdit(row: 0, column: 1, text: name)
        await grid.save(on: fixture.session)
        #expect(grid.applyError == nil)
        #expect(grid.staging.savedRowsNote == nil)
        await grid.buffer.waitUntilFinished()
        #expect(names(in: grid) == [.text(name)])
    }

    private func names(in grid: TableTabState) -> [BerryValue] {
        grid.buffer.state == .complete ? grid.buffer.rows.map { $0[1] } : []
    }

    @Test(arguments: TestServer.postgresFamily)
    func eachTypedRollbackReachesTheGrid(server: TestServer) async throws {
        try await withSession(on: server) { fixture in
            try await fixture.createTable()
            let grid = try await openGrid(fixture)
            #expect(await fixture.transaction.begin(session: fixture.session))
            await apply("two", in: grid, fixture)
            try await fixture.run("SAVEPOINT berry_user")
            await apply("three", in: grid, fixture)

            try await fixture.run("ROLLBACK TO berry_user")
            while names(in: grid) != [.text("two")] { try await Task.sleep(for: .milliseconds(5)) }
            #expect(fixture.transaction.isActive)

            try await fixture.run("ROLLBACK")
            while names(in: grid) != [.text("one")] { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    /// The table was created after the savepoint, so there is nothing left to
    /// read, and reading it all the same would fail.
    @Test(arguments: TestServer.postgresFamily)
    func aTableTheRollbackTookAwayDoesNotCostTheTransaction(server: TestServer) async throws {
        try await withSession(on: server) { fixture in
            #expect(await fixture.transaction.begin(session: fixture.session))
            try await fixture.run("SAVEPOINT berry_user")
            try await fixture.createTable()
            let grid = try await openGrid(fixture)
            await apply("two", in: grid, fixture)

            try await fixture.run("ROLLBACK TO berry_user")

            while names(in: grid) == [.text("two")] || grid.buffer.state == .running {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard case .failed = grid.buffer.state else {
                Issue.record("the grid shows \(grid.buffer.state)")
                return
            }
            try await fixture.run("SELECT 1")
        }
    }

    /// The column the grid sorts by was added after the savepoint.
    @Test(arguments: TestServer.postgresFamily)
    func aColumnTheRollbackTookAwayDoesNotCostTheTransaction(server: TestServer) async throws {
        try await withSession(on: server) { fixture in
            try await fixture.createTable()
            #expect(await fixture.transaction.begin(session: fixture.session))
            try await fixture.run("SAVEPOINT berry_user")
            try await fixture.run("ALTER TABLE \(fixture.table) ADD COLUMN rank INT")
            let grid = try await openGrid(fixture)
            grid.sort(by: "rank", ascending: true, session: fixture.session)
            await grid.buffer.waitUntilFinished()
            await apply("two", in: grid, fixture)

            try await fixture.run("ROLLBACK TO berry_user")

            while names(in: grid) == [.text("two")] || grid.buffer.state == .running {
                try await Task.sleep(for: .milliseconds(5))
            }
            try await fixture.run("SELECT 1")
        }
    }

    /// The filter names the column that was added, and it hides the edited
    /// row, so the grid has neither rows nor columns left to go by.
    @Test(arguments: TestServer.postgresFamily)
    func aFilterOnAColumnTheRollbackTookAwayDoesNotCostTheTransaction(server: TestServer) async throws {
        try await withSession(on: server) { fixture in
            try await fixture.createTable()
            #expect(await fixture.transaction.begin(session: fixture.session))
            try await fixture.run("SAVEPOINT berry_user")
            try await fixture.run("ALTER TABLE \(fixture.table) ADD COLUMN rank INT")
            let grid = try await openGrid(fixture)
            grid.setFilterAndReload("rank IS NULL AND name = 'one'", session: fixture.session)
            await grid.buffer.waitUntilFinished()
            grid.stageEdit(row: 0, column: 1, text: "two")
            await grid.save(on: fixture.session)
            grid.reload(session: fixture.session)
            await grid.buffer.waitUntilFinished()
            #expect(grid.buffer.state == .complete)
            #expect(grid.buffer.columns.isEmpty)

            try await fixture.run("ROLLBACK TO berry_user")

            while grid.buffer.state == .complete || grid.buffer.state == .running {
                try await Task.sleep(for: .milliseconds(5))
            }
            try await fixture.run("SELECT 1")
        }
    }

    /// Text in the filter field that was not submitted can be half a
    /// condition, so the read repeats the filter the rows came from.
    @Test(arguments: TestServer.postgresFamily)
    func aFilterNotSubmittedYetIsLeftAlone(server: TestServer) async throws {
        try await withSession(on: server) { fixture in
            try await fixture.createTable()
            let grid = try await openGrid(fixture)
            #expect(await fixture.transaction.begin(session: fixture.session))
            try await fixture.run("SAVEPOINT berry_user")
            await apply("two", in: grid, fixture)
            grid.filterClause = "name ="

            try await fixture.run("ROLLBACK TO berry_user")

            while names(in: grid) == [.text("two")] || grid.buffer.state == .running {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(names(in: grid) == [.text("one")])
            #expect(grid.filterClause == "name =")
            try await fixture.run("SELECT 1")
        }
    }

    /// Reading once more would stop the read in progress, and a statement
    /// that is cancelled fails like any other. The filter keeps the server
    /// busy for long enough to be cancelled.
    @Test(arguments: TestServer.postgresFamily)
    func aSecondRollbackDoesNotStopTheReadOfTheFirst(server: TestServer) async throws {
        try await withSession(on: server) { fixture in
            try await fixture.createTable()
            let grid = try await openGrid(fixture)
            #expect(await fixture.transaction.begin(session: fixture.session))
            await apply("two", in: grid, fixture)
            grid.setFilterAndReload("pg_sleep(0.5) IS NOT NULL", session: fixture.session)
            await grid.buffer.waitUntilFinished()

            grid.transactionRolledBack(session: fixture.session)
            try await Task.sleep(for: .milliseconds(200))
            grid.transactionRolledBack(session: fixture.session)

            try await Task.sleep(for: .milliseconds(100))
            while grid.buffer.state == .running { try await Task.sleep(for: .milliseconds(5)) }
            try await fixture.run("SELECT 1")
            // The read for the second rollback can be running by now.
            while names(in: grid) != [.text("two")] { try await Task.sleep(for: .milliseconds(5)) }
        }
    }
}
