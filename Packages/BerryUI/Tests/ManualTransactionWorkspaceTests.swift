import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// Grid edits applied while the user's transaction is open, through the
/// workspace that shows both, on a SQLite file.
@MainActor
@Suite("Grid edits in a manual transaction")
struct ManualTransactionWorkspaceTests {
    /// Opens the table `t (id, name)` with the row `(1, one)` in a grid.
    private func withGrid(_ body: (WorkspaceViewModel, Session, TableTabState) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-tx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("data.sqlite").path
        FileManager.default.createFile(atPath: database, contents: nil)
        let setup = try await SQLiteDriver().connect(.sqlite(path: database))
        for sql in ["CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES (1, 'one')"] {
            for try await _ in setup.execute(sql) {}
        }
        await setup.close()

        let workspace = try WorkspaceViewModel(storePath: folder.appendingPathComponent("store.sqlite").path)
        await workspace.openSQLiteFile(at: URL(fileURLWithPath: database))
        let session = try #require(workspace.session, "\(workspace.errorMessage ?? "no session")")
        let object = try #require(workspace.objects.first { $0.name == "t" })
        workspace.select(object)
        let grid = try #require(workspace.tabs.lazy.compactMap { tab in
            if case .table(let state) = tab { state } else { nil }
        }.first)
        while !grid.detailLoaded { try await Task.sleep(for: .milliseconds(5)) }

        try await body(workspace, session, grid)
        workspace.disconnect()
    }

    private func names(in grid: TableTabState) async -> [BerryValue] {
        await grid.buffer.waitUntilFinished()
        return grid.buffer.rows.map { $0[1] }
    }

    private func apply(_ name: String, in grid: TableTabState, on session: Session) async {
        grid.stageEdit(row: 0, column: 1, text: name)
        await grid.save(on: session)
        #expect(grid.applyError == nil)
    }

    /// The grid showed the edit as applied, so it reads the table again.
    @Test func rollbackTakesTheEditOutOfTheGrid() async throws {
        try await withGrid { workspace, session, grid in
            #expect(await workspace.transaction.begin(session: session))
            await apply("two", in: grid, on: session)
            #expect(await names(in: grid) == [.text("two")])
            #expect(workspace.transaction.isActive)
            #expect(!workspace.transaction.isInUse)

            #expect(await workspace.transaction.rollback(session: session))

            #expect(await names(in: grid) == [.text("one")])
        }
    }

    /// Reading it again would discard an edit staged since.
    @Test func rollbackKeepsEditsThatAreStaged() async throws {
        try await withGrid { workspace, session, grid in
            #expect(await workspace.transaction.begin(session: session))
            await apply("two", in: grid, on: session)
            _ = await names(in: grid)
            grid.stageEdit(row: 0, column: 1, text: "three")

            #expect(await workspace.transaction.rollback(session: session))

            #expect(grid.pendingCount == 1)
            #expect(grid.displayValue(row: 0, column: 1) == .text("three"))
        }
    }

    /// The staged edit held the read back that takes the undone one out of
    /// the grid, so that read is still owed once nothing is staged.
    @Test(arguments: [true, false])
    func theGridCatchesUpWithTheRollbackOnceNothingIsStaged(saves: Bool) async throws {
        try await withGrid { workspace, session, grid in
            try await run("INSERT INTO t VALUES (2, 'other')", on: session)
            grid.reload(session: session)
            _ = await names(in: grid)
            #expect(await workspace.transaction.begin(session: session))
            await apply("two", in: grid, on: session)
            _ = await names(in: grid)
            grid.stageEdit(row: 1, column: 1, text: "changed")
            #expect(await workspace.transaction.rollback(session: session))

            if saves { await grid.save(on: session) } else { grid.discard() }

            #expect(await names(in: grid) == [.text("one"), .text(saves ? "changed" : "other")])
        }
    }

    /// The table is back in the database, so the sidebar lists it again.
    @Test func rollbackBringsADroppedTableBackToTheSidebar() async throws {
        try await withGrid { workspace, session, _ in
            @MainActor func waitUntilListed(_ isListed: Bool) async throws {
                let deadline = ContinuousClock.now + hangLimit
                while workspace.objects.contains(where: { $0.name == "t" }) != isListed, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                try #require(workspace.objects.contains { $0.name == "t" } == isListed)
            }
            #expect(await workspace.transaction.begin(session: session))
            workspace.dropObjects(workspace.objects.filter { $0.name == "t" }, presenter: nil)
            try await waitUntilListed(false)
            #expect(workspace.transaction.isActive)

            #expect(await workspace.transaction.rollback(session: session))

            try await waitUntilListed(true)
        }
    }

    /// An error can end the transaction on the server, and with it goes the
    /// edit the grid shows as applied. The trigger fails the statement the
    /// way SQLite's ROLLBACK conflict resolution does
    /// (https://www.sqlite.org/lang_createtrigger.html#raise).
    @Test(.timeLimit(.minutes(3)))
    func aTransactionTheServerEndedTakesTheEditOutOfTheGrid() async throws {
        try await withGrid { workspace, session, grid in
            try await run(
                "CREATE TRIGGER g BEFORE INSERT ON t WHEN NEW.id = 9 BEGIN SELECT RAISE(ROLLBACK, 'refused'); END",
                on: session
            )
            #expect(await workspace.transaction.begin(session: session))
            await apply("two", in: grid, on: session)
            #expect(await names(in: grid) == [.text("two")])

            await #expect(throws: DriverError.self) { try await run("INSERT INTO t VALUES (9, 'nine')", on: session) }

            #expect(!workspace.transaction.isActive)
            while await names(in: grid) != [.text("one")] { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    private func run(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
    }

    @Test(.timeLimit(.minutes(3)))
    func aRollbackTypedInTheEditorTakesTheEditOutOfTheGrid() async throws {
        try await withGrid { workspace, session, grid in
            #expect(await workspace.transaction.begin(session: session))
            await apply("two", in: grid, on: session)
            #expect(await names(in: grid) == [.text("two")])

            try await run("ROLLBACK", on: session)

            while await names(in: grid) != [.text("one")] { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    /// Going back to a savepoint leaves the edit before it applied and the
    /// transaction open, so the ROLLBACK that ends it has to reach the grid
    /// too.
    @Test(.timeLimit(.minutes(3)))
    func eachRollbackTypedInTheEditorReachesTheGrid() async throws {
        try await withGrid { workspace, session, grid in
            #expect(await workspace.transaction.begin(session: session))
            await apply("two", in: grid, on: session)
            _ = await names(in: grid)
            try await run("SAVEPOINT s", on: session)
            await apply("three", in: grid, on: session)
            #expect(await names(in: grid) == [.text("three")])

            try await run("ROLLBACK TO s", on: session)
            while await names(in: grid) != [.text("two")] { try await Task.sleep(for: .milliseconds(5)) }
            #expect(workspace.transaction.isActive)

            try await run("ROLLBACK", on: session)
            while await names(in: grid) != [.text("one")] { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    /// The banner's failure is about the transaction that ended, so it goes
    /// once another one is open.
    @Test(.timeLimit(.minutes(3)))
    func theBannerDropsItsFailureOnceAnotherTransactionOpens() async throws {
        try await withGrid { workspace, session, _ in
            let transaction = workspace.transaction
            try await run("CREATE TABLE u (id INTEGER PRIMARY KEY, p INT REFERENCES u (id) DEFERRABLE INITIALLY DEFERRED)", on: session)
            try await run("PRAGMA foreign_keys = ON", on: session)
            #expect(await transaction.begin(session: session))
            try await run("INSERT INTO u VALUES (1, 99)", on: session)
            #expect(await !transaction.commit(session: session))
            let kept = try #require(transaction.lastError)
            #expect(openTransactionFailure(kept, lastError: transaction.lastError) == kept)

            try await run("ROLLBACK", on: session)
            try await run("BEGIN", on: session)
            while transaction.lastError != nil { try await Task.sleep(for: .milliseconds(5)) }

            #expect(transaction.isActive)
            #expect(openTransactionFailure(kept, lastError: transaction.lastError) == nil)
        }
    }
}
