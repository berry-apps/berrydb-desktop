import AppKit
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import BerryGraph
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Hands out one document and then nothing more until the task that reads or
/// writes is cancelled, as a large collection on a slow server would.
private actor SlowDataSourceConnection: DataSourceConnection {
    private struct Introspector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    nonisolated let id = UUID()
    private(set) var attempts = 0
    private(set) var written = 0

    func listCollections() async throws -> [CollectionRef] { [CollectionRef(name: "users")] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        AsyncThrowingStream { $0.yield(.items([.object([("name", .string("ann"))])])) }
    }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        attempts += 1
        if attempts > 1 { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
        written += 1
        return DataSourceWriteResult(affectedCount: 1)
    }

    func createUser(username: String, password: String, roles: [String]) async throws {}
    func dropUser(username: String) async throws {}
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { Introspector() }
    func ping() async -> Bool { true }
    func close() async {}
}

/// Closes only once `gate` ends, as when the server runs a statement that
/// cannot be stopped.
private actor StuckConnection: DriverConnection {
    static let gate = AsyncStream.makeStream(of: Void.self)

    nonisolated let id = UUID()
    private nonisolated let recorded = RecordedConnection()

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> { recorded.execute(sql) }
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) async throws {}
    nonisolated var introspector: any Introspector { recorded.introspector }
    func ping() async -> Bool { true }
    /// Cancelling the caller does not end it either.
    func close() async { await Task.detached { for await _ in Self.gate.stream {} }.value }
}

private struct StuckDriver: DatabaseDriver {
    static let id = DriverID.sqlite
    static let displayName = "Stuck"
    static let capabilities = Capabilities()
    static let dialect: any SQLDialect = SQLiteDialect()

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection { StuckConnection() }
}

/// A server that never answers a sign-in.
private struct SilentDriver: DatabaseDriver {
    static let id = DriverID.postgres
    static let displayName = "Silent"
    static let capabilities = Capabilities()
    static let dialect: any SQLDialect = PostgresDialect()

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        try await Task.sleep(for: .seconds(3_600))
        throw DriverError.notConnected
    }
}

/// A registered screen whose work is of no use without its tab. The tab is
/// open, and the work runs until it is stopped.
@MainActor
private final class WorkingScreen {
    let tab: String
    let work: Task<Void, Never>
    private weak var workspace: WorkspaceViewModel?

    init(_ title: String, in workspace: WorkspaceViewModel) {
        let id = UUID().uuidString
        WorkspaceScreens.register(WorkspaceScreen(
            id: id, title: title, systemImage: "star", menu: .database, isEnabled: { _ in false }, onOpen: { _ in }, facts: { _ in [] },
            content: { _, _, _ in AnyView(EmptyView()) }
        ))
        workspace.openScreen(id)
        tab = WorkspaceTab.screen(id).id
        work = workspace.startWork(title) { await untilCancelled() }
        self.workspace = workspace
        watch()
    }

    private func watch() {
        guard let workspace else { return }
        guard workspace.tab(for: tab) != nil else { return work.cancel() }
        withObservationTracking {
            _ = workspace.tabs
        } onChange: { [weak self] in
            // Told before the change.
            Task { @MainActor [weak self] in self?.watch() }
        }
    }
}

@MainActor
private func untilCancelled() async {
    while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
}

/// Backups, restores, imports and scripts that run when the app is quit or
/// their window is closed.
@MainActor
@Suite("Work running at the end", .serialized)
struct RunningWorkTests {
    /// What quitting asks about, with a Cancel for an answer. Nil when it
    /// does not ask.
    private func question(_ workspaces: WorkspaceViewModel...) -> UnsavedWork? {
        var question: UnsavedWork?
        let mayQuit = WorkspaceViewModel.mayQuit(workspaces) { work, _, answer in
            question = work
            answer(.cancel)
        }
        #expect(mayQuit == (question == nil))
        return question
    }

    /// Stops only when it is told to, after about a second on any computer.
    private static let slowInsert = """
        INSERT INTO t (name) WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 50000000)
            SELECT 'slow' FROM c WHERE x = 50000000;
        """

    private func file(_ name: String, holding text: String, in fixture: UnsavedWorkFixture) throws -> URL {
        let url = fixture.folder.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// A bundle with three documents of one collection.
    private func bundle(in fixture: UnsavedWorkFixture) throws -> BackupFile {
        let url = fixture.folder.appendingPathComponent("shop")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let manifest = DataSourceBackupService.Manifest(
            kind: "document", driver: "MongoDB", createdAt: "2026-01-01T00:00:00Z", collections: [.init(name: "users")]
        )
        try JSONEncoder().encode(manifest).write(to: url.appendingPathComponent("manifest.json"))
        try Data(String(repeating: "{\"name\": \"ann\"}\n", count: 3).utf8).write(to: url.appendingPathComponent("users.ndjson"))
        return BackupFile(url: url, modified: Date(), isBundle: true)
    }

    @Test(arguments: [true, false])
    func aScriptThatChangesDataIsNamedAndStops(quits: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            workspace.connectionManager = ConnectionManager()
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: """
                INSERT INTO t (name) VALUES ('first');
                \(Self.slowInsert)
                INSERT INTO t (name) VALUES ('last');
                """)
            #expect(question(workspace) == nil)
            document.run(.all, on: try #require(workspace.session), presenter: nil)
            try await until { await document.results.count == 2 }
            let item = UnsavedWork.Item.runningScript(in: document.title)
            #expect(question(workspace)?.items == [item])
            #expect(workspace.unsavedWork(before: .closingWindow).items == [item])
            #expect(workspace.unsavedWork(before: .closingTabs).items.contains(item))
            #expect(!workspace.unsavedWork(before: .quitting).mayFinishOnServer)

            if quits {
                await WorkspaceViewModel.stopWorkAndCloseSessions(of: [workspace], in: workspace.connectionManager)
            } else {
                workspace.closeWorkspace()
                await workspace.closingGraphWork?.value
            }
            try await until { await !document.isRunning }
            #expect(try await fixture.names(in: shop) == [.text("first")])
        }
    }

    /// The line about the transaction says what becomes of what they did.
    @Test func aScriptInATransactionIsNamedBesideIt() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(fixture.workspace.session)
            #expect(await fixture.workspace.transaction.begin(session: session))
            let document = try fixture.newEditor(typing: Self.slowInsert)
            document.run(.all, on: session, presenter: nil)
            #expect(question(fixture.workspace)?.items == [
                .runningScript(in: document.title), .openTransaction,
            ])
            document.cancel()
            try await until { await !document.isRunning }
        }
    }

    /// The other window goes on with the connection, but not with what the
    /// transaction had changed.
    @Test func aStoppedScriptNamesTheTransactionOfTheOtherWindow() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(workspace.session)
            let hasBegun = await workspace.transaction.begin(session: session)
            #expect(hasBegun)
            let other = try fixture.newEditor(typing: "INSERT INTO t (name) VALUES ('other');")
            let tab = try #require(workspace.activeTabID)
            other.run(.all, on: session, presenter: nil)
            try await until { await !other.isRunning }
            #expect(other.results.first?.buffer.state == .complete)
            workspace.detachTab(tab)
            #expect(workspace.unsavedWork(before: .closingWindow).items.isEmpty)

            let document = try fixture.newEditor(typing: Self.slowInsert)
            document.run(.all, on: session, presenter: nil)
            try await until { await document.results.count == 1 }
            let both = [UnsavedWork.Item.runningScript(in: document.title), .transactionAtRisk]
            #expect(workspace.unsavedWork(before: .closingWindow).items == both)
            // The text of a closed tab goes too.
            let script = try #require(workspace.activeTab)
            #expect(workspace.unsavedWork(in: [script], before: .closingTabs).items == [.text(of: document.title)] + both)

            workspace.closeWorkspace()
            try await until { await !document.isRunning }
            // Asked behind the statement. SQLite has rolled back by then,
            // unless the stop came before the first step of the write.
            let left = await session.serverTransactionState()
            try await until { await workspace.transaction.isActive == (left == .open) }
            #expect(workspace.session?.id == session.id)
            workspace.closeDetachedTab(tab)
            await workspace.closingGraphWork?.value
        }
    }

    @Test func aRunningReadAsksNothing() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(fixture.workspace.session)
            let document = try fixture.newEditor(typing: """
                WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 50000000) SELECT count(*) FROM c;
                """)
            document.run(.all, on: session, presenter: nil)
            #expect(document.isRunning)
            #expect(question(fixture.workspace) == nil)
            document.cancel()
            try await until { await !document.isRunning }
        }
    }

    /// Only SQLite has the statistics in tables of the file.
    @Test(arguments: [(DriverID.sqlite, true), (.libsql, true), (.postgres, false)])
    func analyzeIsAChangeWhereItWritesTheFile(driver: DriverID, isChange: Bool) async throws {
        let dialect: any SQLDialect = driver == .postgres ? PostgresDialect() : SQLiteDialect()
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "scripted"),
            connection: RecordedConnection(matching: .contains, hold: HeldStatement("ANALYZE").hold),
            capabilities: Capabilities(transactions: true), dialect: dialect, driverDisplayName: "Scripted", tunnel: nil,
            recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let document = EditorDocument(title: "query 1", text: "SELECT 1; ANALYZE;")
        document.run(.all, on: session, presenter: nil)
        try await until { await document.results.dropFirst().first?.buffer.isStatementRunning == true }
        #expect(document.isChangingData == isChange)
        document.cancel()
        try await until { await !document.isRunning }
        #expect(!document.isChangingData)
    }

    /// It has no sheet of its own, so its tab and its window can go first. A
    /// tab in a window of its own can be the last to close.
    @Test(arguments: [true, false])
    func aRestoreOfABundleIsNamedAndStops(aTabGoesLast: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let connection = SlowDataSourceConnection()
            _ = try fixture.newEditor(typing: "")
            let tab = try #require(workspace.activeTabID)
            RestoreDumpSheet(
                session: nil, dataSourceSession: GateTestSessions.dataSource(connection, isProduction: false),
                running: workspace.runningWork, initialFileURL: try bundle(in: fixture).url, onDismiss: {}
            ).startRestore()
            try await until { await connection.attempts == 2 }
            let item = UnsavedWork.Item.runningRestore(of: "shop", isUndone: false)
            #expect(question(workspace)?.items == [item])
            // The backup is not to be moved away meanwhile.
            #expect(workspace.runningWork.isRestoring("shop"))
            #expect(workspace.unsavedWork(before: .closingWindow).items == [item])
            #expect(workspace.unsavedWork(before: .disconnecting).items == [item])
            // Such a server has no call that stops a write.
            #expect(workspace.unsavedWork(before: .quitting).mayFinishOnServer)

            if aTabGoesLast { workspace.detachTab(tab) }
            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value
            if aTabGoesLast {
                #expect(question(workspace)?.items == [item])
                workspace.closeDetachedTab(tab)
                await workspace.closingGraphWork?.value
            }
            #expect(workspace.runningWork.works.isEmpty)
            #expect(await connection.attempts == 2)
            #expect(await connection.written == 1)
        }
    }

    /// The name of the only work in the question, which must be a backup.
    private func backupInQuestion(_ workspace: WorkspaceViewModel) -> String {
        let items = question(workspace)?.items ?? []
        guard items.count == 1, case .runningBackup(let name) = items[0] else {
            Issue.record("\(items)")
            return ""
        }
        return name
    }

    /// The Cancel button of the sheet and the end of the app both stop it.
    @Test func aStoppedBackupLeavesNoFile() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(workspace.session)
            let rows = """
                INSERT INTO t (name) WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 400000)
                    SELECT hex(randomblob(20)) FROM c
                """
            for try await _ in session.connection.execute(rows) {}
            let backups = fixture.folder.appendingPathComponent("backups")
            try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
            BackupSheet(
                session: session, objects: workspace.objects, location: BackupLocation(url: backups), running: workspace.runningWork,
                onCreated: {}, onCancel: {}
            ).create()
            #expect(backupInQuestion(workspace).wholeMatch(of: /shop [-0-9]+ [.0-9]+\.sql/) != nil)
            try await until { (try? FileManager.default.contentsOfDirectory(atPath: backups.path))?.isEmpty == false }
            await workspace.runningWork.stopAndWait(atMost: hangLimit)
            #expect(try FileManager.default.contentsOfDirectory(atPath: backups.path).isEmpty)
            #expect(question(workspace) == nil)
        }
    }

    /// The stream of a cancelled task ends without an error, so the bundle
    /// would look complete with the first documents of a collection.
    @Test func aStoppedBackupOfCollectionsLeavesNoBundle() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let backups = fixture.folder.appendingPathComponent("backups")
            try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
            DataSourceBackupSheet(
                session: GateTestSessions.dataSource(SlowDataSourceConnection(), isProduction: false),
                collections: ["users"], location: BackupLocation(url: backups), running: workspace.runningWork, onCreated: {}, onCancel: {}
            ).create()
            #expect(backupInQuestion(workspace).hasPrefix(GateTestSessions.connectionName + " "))
            try await until { (try? FileManager.default.contentsOfDirectory(atPath: backups.path))?.isEmpty == false }
            await workspace.runningWork.stopAndWait(atMost: hangLimit)
            #expect(try FileManager.default.contentsOfDirectory(atPath: backups.path).isEmpty)
        }
    }

    @Test func aRestoreInATransactionIsUndone() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let script = try file("shop.sql", holding: "INSERT INTO t (name) VALUES ('first');\n\(Self.slowInsert)\n", in: fixture)
            RestoreDumpSheet(
                session: workspace.session, dataSourceSession: nil, running: workspace.runningWork,
                initialFileURL: script, onDismiss: {}
            ).startRestore()
            #expect(question(workspace)?.items == [.runningRestore(of: "shop.sql", isUndone: true)])
            await workspace.runningWork.stopAndWait(atMost: hangLimit)
            #expect(try await fixture.names(in: shop).isEmpty)
        }
    }

    @Test func anImportWithoutATransactionSaysThatItsRowsStay() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let script = try file(
                "rows.sql", holding: "INSERT INTO t (name) VALUES ('first');\n\(Self.slowInsert)\n", in: fixture
            )
            ImportSQLSheet(
                session: try #require(workspace.session), running: workspace.runningWork, initialFileURL: script,
                options: ImportSQLOptions(wrapInTransaction: false), onDismiss: {}
            ).startImport()
            #expect(question(workspace)?.items == [.runningImport(of: "rows.sql", isUndone: false)])
            try await until { (try? await fixture.names(in: shop)) == [.text("first")] }
            await workspace.runningWork.stopAndWait(atMost: hangLimit)
            #expect(try await fixture.names(in: shop) == [.text("first")])
        }
    }

    /// It cleans up for a moment more.
    @Test func workThatWasStoppedNeedsNoQuestion() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let list = fixture.workspace.runningWork
            let (released, release) = AsyncStream.makeStream(of: Void.self)
            let work = list.start(.runningBackup(of: "shop.sql")) { _ in
                await Task.detached { for await _ in released {} }.value
            }
            #expect(question(fixture.workspace)?.items == [.runningBackup(of: "shop.sql")])
            work.stop()
            #expect(question(fixture.workspace) == nil)
            #expect(list.works.count == 1)
            release.finish()
            try await until { await list.works.isEmpty }
        }
    }

    /// Only its tab can close without a question, as with a backup.
    @Test func workOfScreensIsNamedUntilItEnds() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, list = workspace.runningWork
            let (released, release) = AsyncStream.makeStream(of: Void.self)
            let first = workspace.startWork("Report") { await Self.wait(for: released) }
            let second = workspace.startWork("Diagram") {
                while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
            }
            let both = [UnsavedWork.Item.runningWork("Report"), .runningWork("Diagram")]
            #expect(question(workspace)?.items == both)
            for step in [UnsavedWork.Step.closingWindow, .disconnecting, .connecting] {
                #expect(workspace.unsavedWork(before: step).items == both)
            }
            #expect(workspace.unsavedWork(before: .closingTabs).items.isEmpty)
            #expect(!workspace.unsavedWork(before: .quitting).mayFinishOnServer)

            // It cleans up for a moment more, which needs no question.
            first.cancel()
            #expect(question(workspace)?.items == [.runningWork("Diagram")])
            #expect(list.works.count == 2)
            second.cancel()
            await second.value
            #expect(question(workspace) == nil)
            #expect(list.works.count == 1)
            release.finish()
            await first.value
            #expect(list.works.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func workOfAScreenCanEndWhileTheQuestionIsOpen(closes: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            var asked: [[UnsavedWork.Item]] = [], reply: (@MainActor (UnsavedWork.Answer) -> Void)?
            workspace.askAboutUnsavedWork = { work, _, answer in
                asked.append(work.items)
                reply = answer
            }
            let (released, release) = AsyncStream.makeStream(of: Void.self)
            let work = workspace.startWork("Report") { await Self.wait(for: released) }
            var steps = 0
            workspace.confirmingUnsavedWork(before: .closingWindow, window: nil) { steps += 1 }
            #expect(asked == [[.runningWork("Report")]])
            release.finish()
            await work.value
            #expect(steps == 0)
            reply?(closes ? .discard : .cancel)
            #expect(steps == (closes ? 1 : 0))
            #expect(asked.count == 1)
        }
    }

    /// The window and the app do not wait for it longer than for a backup.
    @Test(arguments: [true, false])
    func workOfAScreenThatDoesNotStopHoldsUpNothing(quits: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let (released, release) = AsyncStream.makeStream(of: Void.self)
            let work = workspace.startWork("Report") { await Self.wait(for: released) }
            let closing: Task<Void, Never>
            if quits {
                closing = Task { await WorkspaceViewModel.stopWorkAndCloseSessions(of: [workspace], in: ConnectionManager()) }
            } else {
                workspace.closeWorkspace()
                closing = try #require(workspace.closingGraphWork)
            }
            let closed: Void? = await boundedAnswer(within: hangLimit) { await closing.value }
            #expect(closed != nil)
            #expect(work.isCancelled)
            #expect(workspace.runningWork.works.count == 1)
            release.finish()
            await work.value
            #expect(workspace.runningWork.works.isEmpty)
        }
    }

    /// A tab in a window of its own goes on, and so does what runs in it.
    @Test func theWorkOfAScreenEndsWithTheWindowOfItsTab() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let inside = WorkingScreen("Inside", in: workspace), apart = WorkingScreen("Apart", in: workspace)
            // As a backup does, this goes on without the tab it began in.
            let report = workspace.startWork("Report") { await untilCancelled() }
            workspace.detachTab(apart.tab)
            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value
            try await end(of: inside.work)
            #expect(workspace.tabs.map(\.id) == [apart.tab])
            #expect(!apart.work.isCancelled && !report.isCancelled)
            #expect(question(workspace)?.items == [.runningWork("Apart"), .runningWork("Report")])

            workspace.closeDetachedTab(apart.tab)
            try await end(of: apart.work)
            try await end(of: report)
            #expect(workspace.runningWork.works.isEmpty)
        }
    }

    @Test func theWorkOfAScreenEndsWithItsTabAlone() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let closed = WorkingScreen("Closed", in: workspace), open = WorkingScreen("Open", in: workspace)
            workspace.closeTab(id: closed.tab)
            try await end(of: closed.work)
            #expect(!open.work.isCancelled)
            #expect(question(workspace)?.items == [.runningWork("Open")])
            workspace.closeTab(id: open.tab)
            try await end(of: open.work)
        }
    }

    enum Place: CaseIterable { case onlyWindow, besideAnotherWindow, windowOfItsOwn }

    /// It reads on connections of its own, which do not close with that of the
    /// window.
    @Test(arguments: Place.allCases)
    func aComparisonOfAccountsEndsWithTheWindowOfItsTab(place: Place) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            workspace.connectionManager = ConnectionManager(driverType: { _ in SilentDriver.self })
            _ = try fixture.newEditor(typing: "")
            let editor = try #require(workspace.activeTabID)
            workspace.openScreen(WorkspaceScreen.accessCompareID)
            let tab = try #require(workspace.activeTabID), model = try #require(workspace.accessCompare)
            let reading = try compare(in: model)
            switch place {
            case .onlyWindow: break
            case .besideAnotherWindow: workspace.detachTab(editor)
            case .windowOfItsOwn: workspace.detachTab(tab)
            }

            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value
            // No command gives this screen a window of its own. The case is
            // there for screens that can have one.
            if place == .windowOfItsOwn {
                #expect(!reading.isCancelled && workspace.accessCompare === model && model.isRunning)
                workspace.closeDetachedTab(tab)
            }
            #expect(reading.isCancelled && workspace.accessCompare == nil && !model.isRunning)
            try await end(of: reading)
            if place == .besideAnotherWindow { workspace.closeDetachedTab(editor) }
        }
    }

    @Test(arguments: [false, true])
    func aComparisonOfSchemasEndsWithTheWindowOfItsTab(besideAnotherWindow: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            workspace.connectionManager = ConnectionManager(driverType: { _ in SilentDriver.self })
            let dev = try await fixture.profile("dev"), live = try await fixture.profile("live")
            _ = try fixture.newEditor(typing: "")
            let editor = try #require(workspace.activeTabID)
            if besideAnotherWindow { workspace.detachTab(editor) }
            workspace.openTool(.compareSchemas)
            let model = try #require(workspace.schemaCompare)
            model.choose(dev.id, for: .source)
            model.choose(live.id, for: .target)
            model.compare()
            #expect(model.phase == .reading)
            let reading = try #require(model.task)

            workspace.closeWorkspace()
            #expect(model.phase == .idle && workspace.schemaCompare == nil)
            try await end(of: reading)
            if besideAnotherWindow { workspace.closeDetachedTab(editor) }
            await workspace.closingGraphWork?.value
        }
    }

    /// As the page of an object does, which can show the routines. The main
    /// window comes back for them and can be closed again before the page.
    @Test(arguments: [false, true])
    func aScreenOpenedBesideAClosedWindowEndsWithIt(mainWindowClosesAgain: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            workspace.connectionManager = ConnectionManager(driverType: { _ in SilentDriver.self })
            _ = try fixture.newEditor(typing: "")
            let editor = try #require(workspace.activeTabID)
            workspace.detachTab(editor)
            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value

            workspace.open(from: editor) { workspace.openScreen(WorkspaceScreen.accessCompareID) }
            let model = try #require(workspace.accessCompare), reading = try compare(in: model)
            #expect(workspace.detachedTabIDs == [editor])
            #expect(workspace.tabs.count == 2)
            if mainWindowClosesAgain { workspace.closeWorkspace() } else { workspace.closeDetachedTab(editor) }
            #expect(workspace.tabs.map(\.id) == (mainWindowClosesAgain ? [editor] : []))
            #expect(workspace.accessCompare == nil && reading.isCancelled && !model.isRunning)
            try await end(of: reading)
            workspace.closeDetachedTab(editor)
            await workspace.closingGraphWork?.value
        }
    }

    /// The main window that comes back has its panes, in which a text can be
    /// run again.
    @Test(arguments: [false, true])
    func aScriptOfAMainWindowShownAgainIsNamedAndStops(mainWindowClosesAgain: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(workspace.session)
            let document = try fixture.newEditor(typing: Self.slowInsert)
            _ = try fixture.newEditor(typing: "")
            let other = try #require(workspace.activeTab)
            workspace.detachTab(other.id)
            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value
            #expect(workspace.unsavedWork(before: .closingWindow).items.isEmpty)

            document.run(.all, on: session, presenter: nil)
            try await until { await document.results.count == 1 }
            let item = UnsavedWork.Item.runningScript(in: document.title)
            #expect(workspace.unsavedWork(before: .closingWindow).items == [item])
            #expect(workspace.unsavedWork(in: [other], before: .closingTabs).items == [item])
            #expect(question(workspace)?.items == [item])

            if mainWindowClosesAgain { workspace.closeWorkspace() } else { workspace.closeDetachedTab(other.id) }
            try await until { await !document.isRunning }
            #expect(document.results.first?.buffer.state == .cancelled)
            if mainWindowClosesAgain {
                #expect(workspace.session?.id == session.id && workspace.detachedTabIDs == [other.id])
                workspace.closeDetachedTab(other.id)
            }
            await workspace.closingGraphWork?.value
        }
    }

    /// A main window that came back can be the last one, and a text can still
    /// be run in it.
    @Test func aMainWindowShownAgainIsAskedAboutOnQuittingWhenItIsTheLast() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(workspace.session)
            let document = try fixture.newEditor(typing: Self.slowInsert)
            _ = try fixture.newEditor(typing: "")
            let other = try #require(workspace.activeTabID)
            workspace.detachTab(other)
            let window = await fixture.mainWindowShownAgain()
            defer { window.close() }
            workspace.closeDetachedTab(other)
            await workspace.closingGraphWork?.value
            #expect(WorkspaceViewModel.openWorkspaces.contains(workspace))

            document.run(.all, on: session, presenter: nil)
            try await until { await document.results.count == 1 }
            let item = UnsavedWork.Item.runningScript(in: document.title)
            #expect(question(workspace)?.items == [item])
            #expect(workspace.unsavedWork(before: .closingWindow).items == [item])

            workspace.closeWorkspace()
            #expect(!WorkspaceViewModel.openWorkspaces.contains(workspace))
            try await until { await !document.isRunning }
            #expect(document.results.first?.buffer.state == .cancelled)
            await workspace.closingGraphWork?.value
        }
    }

    /// It goes on with the connection when the last tab in a window of its own
    /// closes, and ends the session when it closes itself.
    @Test func aMainWindowShownAgainKeepsItsConnection() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(workspace.session)
            _ = try fixture.newEditor(typing: "")
            let other = try #require(workspace.activeTab)
            workspace.detachTab(other.id)
            let window = await fixture.mainWindowShownAgain()
            defer { window.close() }
            let hasBegun = await workspace.transaction.begin(session: session)
            #expect(hasBegun)
            #expect(workspace.unsavedWork(in: [other], before: .closingTabs).items.isEmpty)

            workspace.closeDetachedTab(other.id)
            await workspace.closingGraphWork?.value
            // What would close the connection at the next BEGIN.
            #expect(workspace.transaction.isActive && workspace.transaction.onOpen == nil)
            let answers = await session.connection.ping()
            #expect(answers && WorkspaceViewModel.openWorkspaces.contains(workspace))
            #expect(workspace.unsavedWork(before: .closingWindow).items == [.openTransaction])

            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value
            #expect(!WorkspaceViewModel.openWorkspaces.contains(workspace))
            try await until { await !session.connection.ping() }
        }
    }

    /// The transaction goes on with the window of the other tab.
    @Test func aPaneOfAMainWindowShownAgainClosesWithoutTheTransaction() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(workspace.session)
            _ = try fixture.newEditor(typing: "")
            let pane = try #require(workspace.activeTab)
            _ = try fixture.newEditor(typing: "")
            let other = try #require(workspace.activeTab)
            workspace.detachTab(other.id)
            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value
            let hasBegun = await workspace.transaction.begin(session: session)
            #expect(hasBegun)

            #expect(workspace.unsavedWork(in: [pane], before: .closingTabs).items.isEmpty)
            #expect(workspace.unsavedWork(in: [other], before: .closingTabs).items == [.openTransaction])
            #expect(workspace.unsavedWork(in: [pane, other], before: .closingTabs).items == [.openTransaction])
            workspace.closeDetachedTab(other.id)
            await workspace.closingGraphWork?.value
        }
    }

    /// The reading of two accounts, which goes on until it is stopped.
    private func compare(in model: AccessCompareModel) throws -> Task<Void, Never> {
        model.confirm(AccessCompareModel.Question(
            sides: [.source: ComparedShops.profile("Shop dev"), .target: ComparedShops.profile("Shop live")], names: []
        ))
        return try #require(model.task)
    }

    /// SQLite keeps the transaction, with which the other window goes on.
    @Test(arguments: [false, true])
    func aReadOfSQLiteStopsWithItsWindow(isInTransaction: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(workspace.session)
            _ = try fixture.newEditor(typing: "")
            let other = try #require(workspace.activeTabID)
            workspace.detachTab(other)
            if isInTransaction {
                let hasBegun = await workspace.transaction.begin(session: session)
                #expect(hasBegun)
            }
            let document = try fixture.newEditor(typing: """
                WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 20000000) SELECT count(*) FROM c;
                """)
            document.run(.all, on: session, presenter: nil)
            try await until { await document.results.count == 1 }

            workspace.closeWorkspace()
            try await until { await !document.isRunning }
            let result = try #require(document.results.first)
            #expect(result.buffer.state == .cancelled)
            #expect(workspace.transaction.isActive == isInTransaction)
            workspace.closeDetachedTab(other)
            await workspace.closingGraphWork?.value
        }
    }

    /// A workspace on a scripted server, on which a read of the table `big`
    /// goes on until it is stopped, with an editor that runs nothing yet and
    /// the tab of that table.
    private func withReads(
        on driver: DriverID, isInTransaction: Bool = true, losesTransactionOnStop: Bool = false,
        _ body: @MainActor (WorkspaceViewModel, Session, EditorDocument, TableTabState) async throws -> Void
    ) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let connection = RecordedConnection(matching: .contains, hold: HeldStatement("big").hold)
            await connection.reportTransactionLossOnStop(losesTransactionOnStop)
            let session = Session(
                id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "scripted"),
                connection: connection, capabilities: Capabilities(transactions: true),
                dialect: driver == .mysql ? MySQLDialect() : PostgresDialect(), driverDisplayName: "Scripted", tunnel: nil,
                recordHistory: false
            )
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            workspace.session = session
            if isInTransaction {
                let hasBegun = await workspace.transaction.begin(session: session)
                #expect(hasBegun && workspace.transaction.isActive)
            }
            workspace.newEditorTab(text: "SELECT * FROM big;")
            guard case .editor(let document)? = workspace.activeTab else { throw DriverError.unsupported("no editor opened") }
            workspace.select(SchemaObject(kind: .table, name: "big"))
            guard case .table(let table)? = workspace.activeTab else { throw DriverError.unsupported("no table opened") }
            try await until { await table.buffer.isStatementRunning }
            try await body(workspace, session, document, table)
        }
    }

    /// PostgreSQL gives the transaction up with any statement that is stopped,
    /// MySQL with none.
    @Test(arguments: [DriverID.postgres, .mysql])
    func aReadThatStopsWithItsTabNamesTheTransaction(driver: DriverID) async throws {
        try await withReads(on: driver) { workspace, session, document, table in
            let named: [UnsavedWork.Item] = driver == .postgres ? [.transactionAtRisk] : []
            let tableTab = WorkspaceTab.table(table), editor = WorkspaceTab.editor(document)
            #expect(workspace.unsavedWork(in: [tableTab], before: .closingTabs).items == named)
            #expect(!workspace.hasUnsavedChanges(tableTab))
            // Nothing runs in this one.
            #expect(workspace.unsavedWork(in: [editor], before: .closingTabs).items.isEmpty)
            workspace.closeTab(id: tableTab.id)
            #expect(!table.buffer.isStatementRunning)

            document.run(.all, on: session, presenter: nil)
            try await until { await document.results.first?.buffer.isStatementRunning == true }
            #expect(workspace.unsavedWork(in: [editor], before: .closingTabs).items == named)
            document.cancel()
            try await until { await !document.isRunning }
            #expect(workspace.unsavedWork(in: [editor], before: .closingTabs).items.isEmpty)
        }
    }

    @Test func aReadOutsideATransactionStopsWithItsTabUnasked() async throws {
        try await withReads(on: .postgres, isInTransaction: false) { workspace, _, _, table in
            #expect(workspace.unsavedWork(in: [.table(table)], before: .closingTabs).items.isEmpty)
            #expect(workspace.unsavedWork(in: [.table(table)], before: .rereading).items.isEmpty)
        }
    }

    /// Reload, sort and filter stop the read that runs. Cancel waits for it.
    @Test(arguments: [DriverID.postgres, .mysql])
    func readingATableAgainNamesTheTransactionOfItsRead(driver: DriverID) async throws {
        try await withReads(on: driver) { workspace, session, document, table in
            let asked = UnsavedWorkQuestionTests.Asked()
            workspace.askAboutUnsavedWork = asked.ask
            let named: [UnsavedWork.Item] = driver == .postgres ? [.transactionAtRisk] : []
            let questions = named.isEmpty ? [] : [named]
            let sort: @MainActor () -> Void = {
                workspace.confirmingReread(of: .table(table)) { table.sort(by: "id", ascending: false, session: session) }
            }
            sort()
            #expect(asked.works.map(\.items) == questions)
            #expect((table.loadedSort == nil) == (driver == .postgres))
            asked.answer = .discard
            sort()
            #expect(table.loadedSort?.column == "id")
            table.buffer.cancel()

            document.run(.all, on: session, presenter: nil)
            try await until { await document.results.first?.buffer.isStatementRunning == true }
            let editor = WorkspaceTab.editor(document)
            #expect(workspace.unsavedWork(in: [editor], before: .replacingResults).items == named)
            // Nothing is run again meanwhile, so nothing is asked.
            let count = asked.works.count
            workspace.confirmingReread(of: editor) { document.title = "run again" }
            #expect(asked.works.count == count && document.title != "run again")
            document.cancel()
            try await until { await !document.isRunning }
        }
    }

    /// Nobody asked for the read after an import, so it waits for the one that
    /// runs where stopping that can end the transaction.
    @Test func theRowsOfAnImportWaitForTheReadThatRuns() async throws {
        try await withReads(on: .mysql, losesTransactionOnStop: true) { _, session, _, table in
            let connection = try #require(session.connection as? RecordedConnection)
            let count: @Sendable () -> Int = { connection.statements.filter { $0.contains("big") }.count }
            let before = count()
            table.readOnceNothingIsStaged(session: session)
            for _ in 0..<20 { await Task.yield() }
            #expect(table.buffer.isStatementRunning && count() == before)
            table.buffer.cancel()
            try await until { count() > before }
            table.buffer.cancel()
        }
    }

    /// The other window goes on with the transaction, so the read does too
    /// where stopping it can end that. Nobody is asked then.
    @Test(arguments: [DriverID.postgres, .mysql], [false, true])
    func aReadGoesOnWithoutItsWindowWhereItsStopCostsTheTransaction(driver: DriverID, isInTransaction: Bool) async throws {
        try await withReads(on: driver, isInTransaction: isInTransaction) { workspace, session, document, table in
            workspace.newEditorTab()
            let other = try #require(workspace.activeTabID)
            workspace.detachTab(other)
            document.run(.all, on: session, presenter: nil)
            try await until { await document.results.first?.buffer.isStatementRunning == true }
            #expect(workspace.unsavedWork(before: .closingWindow).items.isEmpty)

            workspace.closeWorkspace()
            let goesOn = driver == .postgres && isInTransaction
            #expect(table.buffer.isStatementRunning == goesOn)
            // Read again in the window that came back, which then closes.
            if !goesOn {
                table.reload(session: session)
                try await until { await table.buffer.isStatementRunning }
            }
            workspace.closeWorkspace()
            #expect(table.buffer.isStatementRunning == goesOn)
            #expect(document.results.first?.buffer.isStatementRunning == goesOn)
            workspace.closeDetachedTab(other)
            try await until { await !document.isRunning }
            #expect(!table.buffer.isStatementRunning)
            await workspace.closingGraphWork?.value
        }
    }

    @Test func workOfAScreenDoesNotKeepAClosedWorkspace() async throws {
        @MainActor final class Closed { weak var workspace: WorkspaceViewModel? }
        let closed = Closed()
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        func startAndClose() throws -> Task<Void, Never> {
            let workspace = try WorkspaceViewModel(storePath: ":memory:")
            closed.workspace = workspace
            let work = workspace.startWork("Report") { await Self.wait(for: released) }
            workspace.closeWorkspace()
            return work
        }
        let work = try startAndClose()
        try await until { await closed.workspace == nil }
        release.finish()
        await work.value
    }

    /// Fails when `work` is still running after the limit, which nothing else
    /// would end.
    private func end(of work: Task<Void, Never>) async throws {
        try await within { await work.value }
    }

    /// Goes on when the task is cancelled.
    private static func wait(for released: AsyncStream<Void>) async {
        await Task.detached { for await _ in released {} }.value
    }

    private func session(
        _ dialect: any SQLDialect, on connection: RecordedConnection = RecordedConnection(), transactions: Bool = true
    ) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false, config: .sqlite(path: ":memory:"),
            connection: connection, capabilities: Capabilities(transactions: transactions),
            dialect: dialect, driverDisplayName: "Test", tunnel: nil, recordHistory: false
        )
    }

    /// MySQL commits at a schema change and has tables that keep their rows.
    @Test func onlySomeServersTakeEverythingBack() {
        #expect(session(PostgresDialect()).undoesAll)
        #expect(session(SQLiteDialect()).undoesAll)
        #expect(!session(MySQLDialect()).undoesAll)
        #expect(!session(SQLiteDialect(), transactions: false).undoesAll)
    }

    /// The transaction of MySQL outlives a statement that is stopped, that of
    /// SQLite a read. For SQL Server and libSQL the connection says whether
    /// theirs may be lost.
    @Test func onlySomeTransactionsMayBeLostWithAStatement() async {
        #expect(session(PostgresDialect()).mayLoseTransactionOnStop && session(PostgresDialect()).mayLoseTransactionWithRead)
        #expect(session(SQLiteDialect()).mayLoseTransactionOnStop && !session(SQLiteDialect()).mayLoseTransactionWithRead)
        #expect(!session(MySQLDialect()).mayLoseTransactionOnStop)
        let connection = RecordedConnection(), server = session(SQLServerDialect(), on: connection)
        #expect(!server.mayLoseTransactionOnStop)
        await connection.reportTransactionLossOnStop(true)
        #expect(server.mayLoseTransactionOnStop && server.mayLoseTransactionWithRead)
    }

    @Test func aConnectionThatDoesNotCloseHoldsUpNoQuit() async throws {
        let manager = ConnectionManager(driverType: { _ in StuckDriver.self })
        _ = try await manager.open(.sqlite(path: ":memory:"))
        let returned: Void? = await boundedAnswer(within: hangLimit) {
            await WorkspaceViewModel.shutDown([], in: manager, within: .milliseconds(200))
        }
        #expect(returned != nil)
        StuckConnection.gate.continuation.finish()
    }

    /// A process of its own is not waited for, and the question says so.
    @Test func aClientIsNotWaitedFor() async throws {
        let list = RunningWorkList()
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        list.start(.runningClient("psql", file: "shop.sql")) { _ in
            await Task.detached { for await _ in released {} }.value
        }
        await list.stopAndWait(atMost: hangLimit)
        #expect(list.items.count == 1)
        release.finish()
        try await until { await list.works.isEmpty }
    }

    /// Otherwise AppKit refuses to quit without asking the app.
    @Test func aSheetWithRunningWorkLetsQuittingAsk() async throws {
        func window(isRunning: Bool) -> NSWindow {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: Color.clear.quittingAsks(while: isRunning))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            return window
        }
        #expect(window(isRunning: false).preventsApplicationTerminationWhenModal)
        #expect(!window(isRunning: true).preventsApplicationTerminationWhenModal)
    }

    /// Nothing is unsaved then, so the usual words would be wrong.
    @Test func theQuestionSpeaksOfRunningWork() throws {
        let english = try ExternalToolFixture.english()
        let backup = UnsavedWork.Item.runningBackup(of: "shop.sql")
        let only = UnsavedWorkAlert.make(for: UnsavedWork(step: .quitting, items: [backup]), bundle: english)
        #expect(only.messageText == "Quit BerryDB while work is running?")
        #expect(only.informativeText == "Still running:\n• Backup “shop.sql”: it stops, and no backup is saved")
        #expect(only.buttons.map(\.title) == ["Quit Anyway", "Cancel"])

        let screen = UnsavedWork(step: .closingWindow, items: [.runningWork("Report")])
        #expect(UnsavedWorkAlert.make(for: screen, bundle: english).informativeText
            == "Still running:\n• “Report”: it stops, and no file is saved")

        let texts = (1...9).map { UnsavedWork.Item.text(of: "query \($0)") }
        let both = UnsavedWorkAlert.make(for: UnsavedWork(step: .quitting, items: texts + [backup]), bundle: english)
        #expect(both.informativeText.contains("And 4 more\n\nStill running:\n• Backup “shop.sql”"))

        let script = UnsavedWork(step: .quitting, items: [.runningScript(in: "query 1")], mayFinishOnServer: true)
        #expect(UnsavedWorkAlert.make(for: script, bundle: english).informativeText == """
            Still running:
            • Statements in “query 1”: they stop, and what is already committed stays

            The server may still finish what it is working on now.
            """)
    }

    /// Nothing is said to be lost: only the stop shows whether it is.
    @Test func theQuestionSaysThatATransactionMayBeRolledBack() throws {
        let english = try ExternalToolFixture.english()
        let line = "• Open transaction: it may be rolled back when its running statement stops"
        let script = UnsavedWork(step: .closingTabs, items: [.runningScript(in: "query 1"), .transactionAtRisk])
        let alert = UnsavedWorkAlert.make(for: script, bundle: english)
        #expect(alert.messageText == "Close while work is running?")
        #expect(alert.informativeText == """
            Still running:
            • Statements in “query 1”: they stop, and what is already committed stays
            \(line)
            """)
        #expect(alert.buttons.map(\.title) == ["Close Anyway", "Cancel"])

        let read = UnsavedWork(step: .closingTabs, items: [.transactionAtRisk])
        #expect(UnsavedWorkAlert.make(for: read, bundle: english).informativeText == "Still running:\n" + line)
        let again = UnsavedWorkAlert.make(for: UnsavedWork(step: .rereading, items: [.transactionAtRisk]), bundle: english)
        #expect(again.messageText == "Reload the rows while a statement is running?")
        #expect(again.informativeText == "Still running:\n" + line && again.buttons.map(\.title) == ["Reload Anyway", "Cancel"])
    }
}
