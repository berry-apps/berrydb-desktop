import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// What a user sees and can do while an import has the connection and
/// something else waits for it.
@MainActor
@Suite("Waiting for the connection")
struct ConnectionWaitTests {
    /// A workspace whose connection runs an import that stands still until
    /// `held` is released.
    @MainActor
    private struct Fixture {
        let workspace: WorkspaceViewModel
        let session: Session
        let connection: RecordedConnection
        let held: HeldStatement
        let running: Task<Void, any Error>

        /// Edits applied from a grid, which have to wait.
        func apply() async throws -> Task<Int, any Error> {
            let (session, queued) = (session, session.gate.queuedCount)
            let edits = Task { try await TransactionScope.run(["INSERT edit"], on: session) }
            try await until { session.gate.queuedCount == queued + 1 }
            return edits
        }
    }

    private func session(on connection: RecordedConnection, driver: DriverID = .postgres) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: driver, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true),
            dialect: driver == .mysql ? MySQLDialect() : PostgresDialect(), driverDisplayName: "PostgreSQL",
            tunnel: nil, recordHistory: false
        )
    }

    private func withImport(_ body: (Fixture) async throws -> Void) async throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let held = HeldStatement("INSERT import")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold,
            tableDetail: TableDetail(
                ref: TableRef(name: "t"),
                columns: [ColumnInfo(
                    name: "id", declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: true
                )],
                indexes: [], foreignKeys: []
            )
        )
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let workspace = try WorkspaceViewModel(storePath: store.path)
        workspace.session = session
        let running = Task {
            let options = TransactionScope.Options(recordHistory: false, work: .csvImport)
            _ = try await TransactionScope.run(on: session, options: options) { runner in
                try await runner.run("INSERT import")
                return (true, .commit)
            }
        }
        try await until { connection.statements.contains("INSERT import") }
        defer { held.release() }
        try await body(Fixture(
            workspace: workspace, session: session, connection: connection, held: held, running: running
        ))
    }

    // MARK: The notice

    @Test func theNoticeNamesTheImportUntilTheWaitEnds() async throws {
        try await withImport { fixture in
            let wait = ConnectionWait()
            let following = Task { await wait.follow(fixture.session.gate, delay: .milliseconds(1)) }
            defer { following.cancel() }

            let first = try await fixture.apply()
            try await until { await wait.shown == .init(blocker: .csvImport, count: 1) }
            let second = try await fixture.apply()
            try await until { await wait.shown == .init(blocker: .csvImport, count: 2) }

            fixture.held.release()
            _ = try await (first.value, second.value)
            try await until { await wait.shown == nil }
        }
    }

    /// Most waits end at once, and a notice for each would flicker.
    @Test func aShortWaitShowsNoNotice() async throws {
        try await withImport { fixture in
            let wait = ConnectionWait()
            let following = Task { await wait.follow(fixture.session.gate, delay: .seconds(3600)) }
            defer { following.cancel() }

            let edits = try await fixture.apply()
            #expect(wait.shown == nil)
            fixture.held.release()
            _ = try await edits.value
            #expect(wait.shown == nil)
        }
    }

    @Test func theNoticeIsTranslatedForEverythingThatCanBlock() throws {
        func bundle(_ language: String) throws -> Bundle {
            let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
            return try #require(Bundle(path: path))
        }
        let blockers: [SessionWork] = [
            .statement, .edits, .schemaChange, .drop, .csvImport, .script, .explain, .transactionControl,
        ]
        let english = try bundle("en"), vietnamese = try bundle("vi")
        let texts = blockers.map { connectionWaitText(.init(blocker: $0, count: 1), bundle: english) }
        let translated = blockers.map { connectionWaitText(.init(blocker: $0, count: 1), bundle: vietnamese) }
        #expect(Set(texts).count == blockers.count)
        #expect(Set(texts).isDisjoint(with: translated))
        for bundle in [english, vietnamese] {
            let text = connectionWaitText(.init(blocker: .drop, count: 3), bundle: bundle)
            #expect(text.contains("3"))
            #expect(!text.contains("%"))
        }
    }

    // MARK: Giving up

    @Test func cancelGivesUpTheWaitAndLeavesTheImport() async throws {
        try await withImport { fixture in
            let edits = try await fixture.apply()

            fixture.session.gate.stopWaiting()

            await #expect(throws: DriverError.self) { try await within { try await edits.value } }
            #expect(fixture.connection.cancelRequests == 0)
            fixture.held.release()
            try await fixture.running.value
            #expect(fixture.connection.statements.last == "COMMIT")
            #expect(!fixture.connection.statements.contains("INSERT edit"))
        }
    }

    /// The plan is made on another connection, so the import is not what the
    /// user means to stop.
    @Test func cancelWhileATabExplainsLeavesTheImport() async throws {
        try await withImport { fixture in
            let stuck = HeldStatement("EXPLAIN")
            let side = RecordedConnection(matching: .contains, hold: stuck.hold)
            let plans = SplitPlans(main: fixture.connection, side: side)
            fixture.workspace.newEditorTab(text: "SELECT 1")
            guard case .editor(let document)? = fixture.workspace.activeTab else {
                Issue.record("no editor tab opened")
                return
            }
            document.explain(on: plans.session, through: plans.router, presenter: nil)
            try await until { side.statements == ["EXPLAIN (VERBOSE, FORMAT JSON) SELECT 1"] }

            document.stop()

            try await until { await !document.isRunning }
            #expect(fixture.connection.cancelRequests == 0)
            fixture.held.release()
            try await fixture.running.value
            #expect(fixture.connection.statements.last == "COMMIT")
            await plans.router.closeAll()
        }
    }

    /// The tab's own statement still waits, so the one that runs is not its.
    @Test func cancelInAnEditorTabLeavesTheImport() async throws {
        try await withImport { fixture in
            let document = EditorDocument(title: "Other", text: "SELECT 7")
            document.run(.all, on: fixture.session, presenter: nil)
            let gate = fixture.session.gate
            try await until { gate.queuedCount == 1 }

            document.stop()

            try await until { gate.queuedCount == 0 }
            #expect(document.results.map(\.buffer.cancellation) == [.notCarriedOut])
            #expect(fixture.connection.cancelRequests == 0)
            fixture.held.release()
            try await fixture.running.value
            #expect(!fixture.connection.statements.contains { $0.contains("SELECT 7") })
        }
    }

    /// Cancel with an idle editor in front, and closing one, must leave what
    /// another tab runs.
    @Test func anIdleEditorTabStopsNothing() async throws {
        let held = HeldStatement("SELECT 7")
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let running = EditorDocument(title: "Running", text: "SELECT 7")
        running.run(.all, on: session, presenter: nil)
        try await until { connection.statements.contains { $0.contains("SELECT 7") } }

        EditorDocument(title: "Idle", text: "SELECT 8").stop()
        #expect(running.isRunning)

        running.stop()
        try await until { session.gate.isFree }
        #expect(running.results.map(\.buffer.cancellation) == [.cancelled])
    }

    /// Both run on one connection, where a cancel of what runs there would
    /// reach the statement of the other tab.
    @Test func stopEndsOnlyTheStatementOfItsOwnTab() async throws {
        let held = HeldStatement("UPDATE")
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let other = EditorDocument(title: "Other", text: "UPDATE a SET v = 1")
        let stopped = EditorDocument(title: "Stopped", text: "UPDATE b SET v = 1")
        for document in [other, stopped] { document.run(.all, on: session, presenter: nil) }
        try await until { connection.statements.count == 2 }

        stopped.stop()

        try await until { await !stopped.isRunning }
        #expect(stopped.results.map(\.buffer.cancellation) == [.notCarriedOut])
        #expect(connection.cancelRequests == 0)
        held.release()
        try await until { await !other.isRunning }
        #expect(other.results.map(\.buffer.state) == [.complete])
    }

    /// Such a statement has no columns, so the tab shows its messages. Where
    /// the server gives no count, as PostgreSQL does for some statements,
    /// "0 rows returned" would say nothing of what it changed.
    @Test(arguments: [3, nil] as [Int64?])
    func theMessagesSayThatAWriteWasCarriedOutBeforeTheStop(affected: Int64?) async throws {
        let (buffer, run) = (ResultBuffer(), StatementRun())
        #expect(run.begin("DELETE FROM t", driver: .postgres))
        let (stream, sender) = AsyncThrowingStream.makeStream(of: ResultEvent.self, throwing: (any Error).self)
        buffer.consume(stream, run: run)
        #expect(run.succeed() == .success)
        buffer.stop(within: hangLimit)
        sender.yield(.complete(QueryStats(rowsAffected: affected, duration: .zero)))
        sender.finish()
        try await within { await buffer.waitUntilFinished() }
        let line = EditorTabView.messageLine(EditorResult(
            sql: "DELETE FROM t", buffer: buffer, origin: .run, sessionID: nil, rowLimit: nil
        ))
        let note = L("The statement was carried out before it could be stopped.")
        #expect(affected == nil ? line == note : line.hasPrefix(note + " " + L("\(3) row(s) affected")))
    }

    /// Rows a write returned do not count once it is undone.
    @Test(arguments: [(DriverID.postgres, false), (.mysql, true)])
    func theRowsKeptAreNamedUnlessTheWriteIsUndone(driver: DriverID, areNamed: Bool) async throws {
        let (buffer, run) = (ResultBuffer(), StatementRun())
        #expect(run.begin("DELETE FROM t RETURNING a", driver: driver))
        let (stream, sender) = AsyncThrowingStream.makeStream(of: ResultEvent.self, throwing: (any Error).self)
        buffer.consume(stream, run: run)
        sender.yield(.columns([ColumnMeta(name: "a", declaredType: "")]))
        sender.yield(.rows([[.int(1)], [.int(2)]]))
        sender.finish(throwing: DriverError.cancelled)
        try await within { await buffer.waitUntilFinished() }
        let line = EditorTabView.messageLine(EditorResult(
            sql: "DELETE FROM t RETURNING a", buffer: buffer, origin: .run, sessionID: nil, rowLimit: nil
        ))
        #expect(line.contains(L("Kept \(2) received rows.")) == areNamed)
    }

    /// Not of a statement that can end a transaction itself: MySQL commits
    /// the open one before DDL (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html).
    @Test(arguments: [
        ("BEGIN; DELETE FROM t", DriverID.postgres, true), ("START TRANSACTION; ALTER TABLE t ADD c INT", .mysql, false),
    ])
    func theMessagesSayThatTheTransactionIsUndone(text: String, driver: DriverID, isSaid: Bool) async throws {
        let held = HeldStatement("DELETE", "ALTER")
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        let session = session(on: connection, driver: driver)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let document = EditorDocument(title: "Stopped", text: text)
        document.run(.all, on: session, presenter: GateTestPrompter(.approve))
        try await until { connection.statements.contains { $0.contains("DELETE") || $0.contains("ALTER") } }
        await connection.reportServerTransactionState(.none)

        document.stop()

        try await until { await !document.isRunning }
        let line = EditorTabView.messageLine(try #require(document.results.last))
        #expect(line.hasPrefix(L("Stopped.")))
        #expect(line.hasSuffix(L("The transaction that was open has ended, so its changes in tables that support transactions were undone.")) == isSaid)
    }

    @Test func aStoppedStatementIsExplainedInBothLanguages() throws {
        func bundle(_ language: String) throws -> Bundle {
            let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
            return try #require(Bundle(path: path))
        }
        let (english, vietnamese) = (try bundle("en"), try bundle("vi"))
        #expect(stopNote(.cancelled) == nil)
        #expect(stopNote(.unconfirmed, bundle: english)?.contains("may have been carried out") == true)
        for status in [ExecutedStatement.Status.notCarriedOut, .unconfirmed] {
            #expect(stopNote(status, bundle: english) != stopNote(status, bundle: vietnamese))
        }
    }

    /// The columns were not read, which says nothing about the table.
    @Test func aTableWhoseWaitWasStoppedCanBeEditedAfterAReload() async throws {
        try await withImport { fixture in
            let gate = fixture.session.gate
            let table = TableTabState(object: SchemaObject(kind: .table, name: "t"))
            table.load(session: fixture.session, catalog: SchemaCatalog(session: fixture.session))
            // The rows wait first, then the columns.
            for _ in 1...2 {
                try await until { gate.queuedCount == 1 }
                gate.stopWaiting()
            }
            fixture.held.release()
            try await fixture.running.value
            #expect(!table.canEdit)

            table.reload(session: fixture.session)
            try await until { await table.canEdit }
        }
    }

    @Test func aResultWhoseWaitWasStoppedCanStillBecomeEditable() async throws {
        try await withImport { fixture in
            let gate = fixture.session.gate
            let catalog = SchemaCatalog(session: fixture.session)
            let buffer = ResultBuffer()
            buffer.consume(AsyncThrowingStream { continuation in
                continuation.yield(.columns([ColumnMeta(name: "id", declaredType: "int")]))
                continuation.yield(.rows([[.int(1)]]))
                continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                continuation.finish()
            })
            let editing = ResultEditState()
            func resolve() async {
                await editing.resolve(
                    sql: "SELECT * FROM t", buffer: buffer, objects: [SchemaObject(kind: .table, name: "t")],
                    catalog: catalog
                )
            }
            let first = Task { await resolve() }
            try await until { gate.queuedCount == 1 }
            gate.stopWaiting()
            await first.value
            #expect(!editing.canEdit)
            #expect(editing.readOnlyReason != nil)

            fixture.held.release()
            await resolve()
            #expect(editing.canEdit)
            #expect(editing.readOnlyReason == nil)
        }
    }

    /// The tab's own plan runs in a scope as well. Its result ends, and with
    /// it the statement, which the driver then cancels on the server.
    @Test func cancelInAnEditorTabStopsItsOwnPlan() async throws {
        let held = HeldStatement("EXPLAIN")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
        )
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let document = EditorDocument(title: "Plan", text: "SELECT 7")
        document.explain(on: session)
        try await until { connection.statements.contains { $0.contains("EXPLAIN") } }
        #expect(session.gate.running == .explain)

        document.cancel()

        // `held` is never released, so only the cancellation can end it.
        try await until { session.gate.isFree }
    }

    /// Whatever waits must not be run on the way out.
    @Test func disconnectEndsTheWait() async throws {
        try await withImport { fixture in
            let edits = try await fixture.apply()

            fixture.workspace.disconnect()

            let error = await #expect(throws: DriverError.self) { try await within { try await edits.value } }
            #expect(error?.localizedDescription == DriverError.notConnected.localizedDescription)
            #expect(!fixture.connection.statements.contains("INSERT edit"))
        }
    }
}
