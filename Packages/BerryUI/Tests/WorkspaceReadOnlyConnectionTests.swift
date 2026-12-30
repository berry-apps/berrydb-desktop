@testable import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryUI

/// The workspace owns one read-only connection per session and closes it
/// with the session, and forgets what the session's own connection held.
/// A temporary store and SQLite file; no Keychain.
///
/// Serialized: every test registers the SQLite driver in the process-wide
/// registry, like the other suites that open an in-process database.
@MainActor
@Suite("Workspace read-only connections", .serialized)
struct WorkspaceReadOnlyConnectionTests {
    private let store = TemporaryStoreFile()

    /// The latest result of a reading.
    @MainActor
    private final class Seen {
        var last: ReadingResult?
    }

    private func tempDatabase() -> URL {
        let path = NSTemporaryDirectory() + "berry-readonly-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        return URL(fileURLWithPath: path)
    }

    private func openWorkspace() async throws -> (WorkspaceViewModel, Session) {
        DriverRegistry.register(SQLiteDriver.self)
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        viewModel.readOnlyConnections = .unhurried()
        viewModel.planRouter = .unhurried()
        await viewModel.openSQLiteFile(at: tempDatabase())
        return (viewModel, try #require(viewModel.session))
    }

    /// Runs `sql` on the session's own connection the way the editor does,
    /// through the statement path that feeds the session state tracker.
    private func runInEditor(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
    }

    /// Waits up to 150 seconds for work the workspace runs on a task it
    /// does not keep, such as disconnect's rollback.
    private func waitUntil(_ what: String, _ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(240)
        while await !condition() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                Issue.record("\(what) did not happen in time")
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test func aSessionHasItsReadOnlyConnectionUntilItDisconnects() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()

        guard case .readOnly(let lease) = await viewModel.readOnlyRoute(for: session) else {
            Issue.record("expected the read-only connection")
            return
        }
        #expect(lease.connection.id != session.connection.id)
        await lease.finish(failed: false)
        #expect(await viewModel.readOnlyConnections.cachedSessionCount == 1)

        viewModel.disconnect()
        await viewModel.closingGraphWork?.value

        #expect(await viewModel.readOnlyConnections.cachedSessionCount == 0)
        guard case .unavailable = await viewModel.readOnlyRoute(for: session) else {
            Issue.record("a closed session got a connection again")
            return
        }
    }

    /// The session has no tunnel and no transaction, so it stays open. Its
    /// reading would go on where nobody sees it.
    @Test func aReadingOfATableEndsWithTheLastWindow() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()
        let (seen, reading) = try await startEndlessReading(on: session)

        viewModel.closeWorkspace()
        await viewModel.closingGraphWork?.value

        await reading.value
        #expect(seen.last?.end == .early(.stopped))
        #expect(seen.last?.number(.rows)?.value == nil)
    }

    /// While windows are open. The server would go on with it.
    @Test func quittingEndsAReadingOfATable() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()
        let (seen, reading) = try await startEndlessReading(on: session)

        await WorkspaceViewModel.shutDown([viewModel], in: ConnectionManager(), within: .seconds(100))

        await reading.value
        #expect(seen.last?.end == .early(.stopped))
    }

    /// Returns once the reading has begun.
    private func startEndlessReading(on session: Session) async throws -> (Seen, Task<Void, Never>) {
        try await runInEditor(
            "CREATE VIEW endless AS WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i FROM n", on: session
        )
        let results = BoundedReader(session: session).run(
            TableReading(table: TableRef(name: "endless"), measures: [.rows]), as: .whole,
            within: ReadingLimits(statement: .seconds(600), run: .seconds(600), rests: false)
        )
        let seen = Seen()
        let reading = Task { @MainActor in
            for await result in results { seen.last = result }
        }
        await waitUntil("the first result") { seen.last != nil }
        #expect(seen.last?.isOver == false)
        return (seen, reading)
    }

    @Test func openingAnotherConnectionClosesTheOldSessionsOne() async throws {
        defer { store.remove() }
        let (viewModel, first) = try await openWorkspace()
        if case .readOnly(let lease) = await viewModel.readOnlyRoute(for: first) { await lease.finish(failed: false) }
        #expect(await viewModel.readOnlyConnections.cachedSessionCount == 1)

        await viewModel.openSQLiteFile(at: tempDatabase())
        await viewModel.closingGraphWork?.value

        let second = try #require(viewModel.session)
        #expect(second.id != first.id)
        #expect(await viewModel.readOnlyConnections.cachedSessionCount == 0)
        guard case .readOnly(let lease) = await viewModel.readOnlyRoute(for: second) else {
            Issue.record("expected the new session's read-only connection")
            return
        }
        await lease.finish(failed: false)
    }

    /// Automatic runs would not see the rows of the toolbar's transaction on
    /// another connection, so they go to the card until it ends.
    @Test func anOpenEditorTransactionSendsAutomaticRunsToTheCard() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()

        #expect(await viewModel.transaction.begin(session: session))
        #expect(viewModel.transaction.isActive)
        guard case .unavailable(.sessionState) = await viewModel.readOnlyRoute(for: session) else {
            Issue.record("expected the card while the transaction is open")
            return
        }
        #expect(await viewModel.transaction.rollback(session: session))
        guard case .readOnly(let lease) = await viewModel.readOnlyRoute(for: session) else {
            Issue.record("expected the read-only connection once the transaction ended")
            return
        }
        await lease.finish(failed: false)
    }

    /// Every connect gives the workspace a new transaction controller, and
    /// the route reads the current one: a transaction the old session left
    /// open does not hold the new session's runs back. It ended with the old
    /// connection, so the old controller reports none either.
    @Test func aTransactionLeftOnTheOldSessionDoesNotHoldTheNewOne() async throws {
        defer { store.remove() }
        let (viewModel, first) = try await openWorkspace()
        if case .readOnly(let lease) = await viewModel.readOnlyRoute(for: first) { await lease.finish(failed: false) }
        let old = viewModel.transaction
        #expect(await old.begin(session: first))
        #expect(old.isActive)

        await viewModel.openSQLiteFile(at: tempDatabase())
        await viewModel.closingGraphWork?.value

        #expect(viewModel.transaction !== old)
        #expect(!old.isActive)
        let second = try #require(viewModel.session)
        guard case .readOnly(let lease) = await viewModel.readOnlyRoute(for: second) else {
            Issue.record("expected the new session's read-only connection")
            return
        }
        await lease.finish(failed: false)
    }

    @Test func closingTheWindowClosesTheReadOnlyConnections() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()
        if case .readOnly(let lease) = await viewModel.readOnlyRoute(for: session) { await lease.finish(failed: false) }
        #expect(await viewModel.readOnlyConnections.cachedSessionCount == 1)

        viewModel.closeWorkspace()
        await viewModel.closingGraphWork?.value

        #expect(await viewModel.readOnlyConnections.cachedSessionCount == 0)
    }

    /// The session outlives its window, and an assistant turn still running
    /// can ask for the read-only connection after the window closed. None
    /// opens: nothing would close it at quit, since a closed workspace is no
    /// longer among those the quit path closes.
    @Test func closingTheWindowStopsLaterOpens() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()

        viewModel.closeWorkspace()
        await viewModel.closingGraphWork?.value
        let route = await viewModel.readOnlyRoute(for: session)

        if case .readOnly(let lease) = route {
            Issue.record("a closed workspace opened a read-only connection")
            await lease.finish(failed: false)
            await viewModel.readOnlyConnections.closeAll()
        }
        #expect(await viewModel.readOnlyConnections.cachedSessionCount == 0)
    }

    // MARK: Plans

    /// The connection for plans opens with the first plan, and closes with
    /// the session, with another session taking its place, and with the
    /// window.
    @Test func thePlanConnectionClosesWithItsSession() async throws {
        defer { store.remove() }
        let (viewModel, first) = try await openWorkspace()
        let pool = viewModel.planRouter.readOnly
        #expect(await pool.cachedSessionCount == 0)
        func explain(on session: Session) async throws {
            let document = EditorDocument(title: "Plan", text: "SELECT * FROM sqlite_master")
            document.explain(on: session, through: viewModel.planRouter, presenter: nil)
            await waitUntil("the plan") { !document.isRunning }
            #expect(document.results.first?.buffer.state == .complete)
        }

        try await explain(on: first)
        #expect(await pool.cachedSessionCount == 1)
        #expect(await viewModel.readOnlyConnections.cachedSessionCount == 0)

        await viewModel.openSQLiteFile(at: tempDatabase())
        await viewModel.closingGraphWork?.value
        #expect(await pool.cachedSessionCount == 0)

        try await explain(on: try #require(viewModel.session))
        #expect(await pool.cachedSessionCount == 1)
        viewModel.disconnect()
        await viewModel.closingGraphWork?.value
        #expect(await pool.cachedSessionCount == 0)

        await viewModel.openSQLiteFile(at: tempDatabase())
        try await explain(on: try #require(viewModel.session))
        #expect(await pool.cachedSessionCount == 1)
        viewModel.closeWorkspace()
        await viewModel.closingGraphWork?.value
        #expect(await pool.cachedSessionCount == 0)
    }

    // MARK: What the session's own connection held

    @Test func disconnectingForgetsWhatTheSessionHeld() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()
        try await runInEditor("CREATE TEMP TABLE scratch (id INTEGER)", on: session)
        #expect(SessionStateTracker.shared.state(for: session.id).hasSessionLocalState)

        viewModel.disconnect()

        await waitUntil("forgetting the temporary table") {
            !SessionStateTracker.shared.state(for: session.id).hasSessionLocalState
        }
    }

    @Test func openingAnotherConnectionForgetsWhatTheOldSessionHeld() async throws {
        defer { store.remove() }
        let (viewModel, first) = try await openWorkspace()
        try await runInEditor("CREATE TEMP TABLE scratch (id INTEGER)", on: first)
        #expect(SessionStateTracker.shared.state(for: first.id).hasSessionLocalState)

        await viewModel.openSQLiteFile(at: tempDatabase())
        await viewModel.closingGraphWork?.value

        #expect(!SessionStateTracker.shared.isTracking(sessionID: first.id))
    }

    /// Disconnecting rolls an open editor transaction back through the
    /// statement path that feeds the tracker. The session is forgotten only
    /// after that rollback, which would otherwise record it again for good.
    @Test func aSessionClosedWithAnOpenTransactionIsNotRecordedAgain() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()
        let transaction = viewModel.transaction
        #expect(await transaction.begin(session: session))
        #expect(SessionStateTracker.shared.isTracking(sessionID: session.id))
        // Closing the connection would undo the work too, so the ROLLBACK
        // itself is what shows that the workspace sent one.
        var rolledBack = false
        transaction.onRollback = { rolledBack = true }

        viewModel.disconnect()

        await waitUntil("the rollback, then forgetting the session") {
            !transaction.isActive && !SessionStateTracker.shared.isTracking(sessionID: session.id)
        }
        #expect(rolledBack)
    }

    @Test func closingTheWindowForgetsWhatTheSessionHeld() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()
        try await runInEditor("CREATE TEMP TABLE scratch (id INTEGER)", on: session)
        #expect(SessionStateTracker.shared.state(for: session.id).hasSessionLocalState)

        viewModel.closeWorkspace()
        await viewModel.closingGraphWork?.value

        #expect(!SessionStateTracker.shared.isTracking(sessionID: session.id))
    }
}
