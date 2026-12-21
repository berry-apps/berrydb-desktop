import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryUI

/// `DestructiveStatementRunner.run` — the Truncate/Drop context menu path
/// (`WorkspaceViewModel.runDestructiveStatements`) that runs a fixed
/// statement directly through `QueryService` (native DangerGuard confirm)
/// instead of opening an editor tab to review first, since there's nothing
/// to review (the statement is exactly what the menu item said).
/// The user expects a confirm-then-run flow, not an editor tab.
///
/// Tests the free function against a bare `Session` built via
/// `ConnectionManager`. `QueryService.writePrompter` is process-wide, and
/// only the app installs the NSAlert-based one. The test prompter answers
/// only for the session it was made for and acts as if absent for any other,
/// so a suite running at the same time is never answered by it. `.serialized`
/// protects this suite's own tests from each other, since they all swap the
/// same global.
@Suite("DestructiveStatementRunner.run", .serialized)
struct WorkspaceViewModelDestructiveStatementsTests {
    private func makeSession() async throws -> Session {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-destructive-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let manager = ConnectionManager()
        return try await manager.open(.sqlite(path: path))
    }

    private func exec(_ sql: String, on session: Session) async throws {
        for try await _ in session.connection.execute(sql) {}
    }

    private struct CountingPrompter: WritePrompter {
        let sessionID: UUID
        let approve: Bool
        let count: CountBox

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            guard prompt.target.sessionID == sessionID else {
                return prompt.isProduction ? .declined : .approved(typed: prompt.expectedTypedName)
            }
            count.increment()
            return approve ? .approved(typed: prompt.expectedTypedName) : .declined
        }
    }

    private final class CountBox: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    @Test func aSingleStatementAsksOnceAndRunsWhenApproved() async throws {
        let session = try await makeSession()
        try await exec("CREATE TABLE t (x INTEGER)", on: session)
        try await exec("INSERT INTO t VALUES (1), (2)", on: session)

        let previous = QueryService.writePrompter
        let previousConfirms = QueryService.confirmsDataDeletion
        let count = CountBox()
        QueryService.writePrompter = CountingPrompter(sessionID: session.id, approve: true, count: count)
        QueryService.confirmsDataDeletion = true
        defer {
            QueryService.writePrompter = previous
            QueryService.confirmsDataDeletion = previousConfirms
        }

        let error = await DestructiveStatementRunner.run(["DELETE FROM t"], on: session)

        #expect(error == nil)
        #expect(count.value == 1)
        let rows = try await drain("SELECT count(*) FROM t", on: session)
        #expect(rows == [[.int(0)]], "approved statement must have run")
    }

    @Test func aSingleStatementDoesNotRunWhenDenied() async throws {
        let session = try await makeSession()
        try await exec("CREATE TABLE t (x INTEGER)", on: session)
        try await exec("INSERT INTO t VALUES (1), (2)", on: session)

        let previous = QueryService.writePrompter
        let previousConfirms = QueryService.confirmsDataDeletion
        let count = CountBox()
        QueryService.writePrompter = CountingPrompter(sessionID: session.id, approve: false, count: count)
        QueryService.confirmsDataDeletion = true
        defer {
            QueryService.writePrompter = previous
            QueryService.confirmsDataDeletion = previousConfirms
        }

        let error = await DestructiveStatementRunner.run(["DELETE FROM t"], on: session)

        #expect(error == nil, "a user cancel is not an error")
        #expect(count.value == 1)
        let rows = try await drain("SELECT count(*) FROM t", on: session)
        #expect(rows == [[.int(2)]], "denied statement must not have run")
    }

    /// Drop Selected Objects (N>1): one summary confirm for the whole batch,
    /// not one per statement — mirrors `EditorDocument.runStatements` exactly.
    @Test func multipleStatementsAskOnceForTheWholeBatch() async throws {
        let session = try await makeSession()
        try await exec("CREATE TABLE a (x INTEGER)", on: session)
        try await exec("CREATE TABLE b (x INTEGER)", on: session)

        let previous = QueryService.writePrompter
        let previousConfirms = QueryService.confirmsDataDeletion
        let count = CountBox()
        QueryService.writePrompter = CountingPrompter(sessionID: session.id, approve: true, count: count)
        QueryService.confirmsDataDeletion = true
        defer {
            QueryService.writePrompter = previous
            QueryService.confirmsDataDeletion = previousConfirms
        }

        let error = await DestructiveStatementRunner.run(
            ["DROP TABLE IF EXISTS a;", "DROP TABLE IF EXISTS b;"], on: session
        )

        #expect(error == nil)
        #expect(count.value == 1, "N destructive statements must ask once, not N times")
        let remaining = try await drain("SELECT name FROM sqlite_master WHERE type = 'table'", on: session)
        #expect(remaining.isEmpty, "both tables must have been dropped")
    }

    @Test func aFailingStatementReturnsItsErrorMessage() async throws {
        let session = try await makeSession()

        let previous = QueryService.writePrompter
        let previousConfirms = QueryService.confirmsDataDeletion
        QueryService.writePrompter = CountingPrompter(sessionID: session.id, approve: true, count: CountBox())
        QueryService.confirmsDataDeletion = true
        defer {
            QueryService.writePrompter = previous
            QueryService.confirmsDataDeletion = previousConfirms
        }

        // No "IF EXISTS" — dropping a table that was never created fails.
        let error = await DestructiveStatementRunner.run(["DROP TABLE never_existed;"], on: session)

        #expect(error != nil)
    }

    private func drain(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}

/// The NSAlert-based prompter is process-wide state, so constructing a view
/// model must never install it. Test suites build `WorkspaceViewModel`s while
/// other suites have their own prompter installed for a `DELETE FROM t`; an
/// initializer that overwrote the slot handed those statements the real
/// prompter, and its `NSAlert.runModal()` held the main thread of a CI run,
/// with nobody to dismiss it, until the job timed out.
@Suite("Write prompter wiring")
struct WritePrompterWiringTests {
    @MainActor
    @Test func constructingAWorkspaceViewModelLeavesTheWritePrompterAlone() throws {
        let path = NSTemporaryDirectory() + "berry-wiring-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }

        _ = try WorkspaceViewModel(storePath: path)

        #expect(!(QueryService.writePrompter is AlertWritePrompter))
    }
}
