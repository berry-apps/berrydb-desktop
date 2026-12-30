import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverQdrant
import BerryDriverRedis
import BerryDriverSQLite
import BerryDriverTestKit
import BerryKeyValueKit
import BerryStore
import Foundation
import SQLite3
import Testing
import os

@testable import BerryCore
@testable import BerryTunnel
@testable import BerryUI

/// A host key store under the temporary directory, so the throwaway keys
/// of `LoopbackSSHServer` are never pinned in the app's own store.
private struct TemporaryKnownHosts {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
    var store: KnownHostsStore { KnownHostsStore(fileURL: url) }
    func remove() { try? FileManager.default.removeItem(at: url) }
}

/// Waits until `watch` is in the state `accepts` takes.
@MainActor
private func wait(for watch: TunnelWatch, _ accepts: @escaping @MainActor (TunnelWatch.State) -> Bool) async throws {
    try await until { await MainActor.run { accepts(watch.state) } }
}

private func isDown(_ state: TunnelWatch.State) -> Bool {
    if case .down = state { true } else { false }
}

private func hasStopped(_ state: TunnelWatch.State) -> Bool {
    if case .down(let status) = state, case .stopped = status.phase { true } else { false }
}

private func hasFailed(_ state: TunnelWatch.State) -> Bool {
    if case .failed = state { true } else { false }
}

/// Runs `sql` in an editor tab of its own session and returns the result.
@MainActor
private func result(of sql: String, in document: EditorDocument, on session: Session) async -> ResultBuffer? {
    document.text = sql
    await withCheckedContinuation { continuation in
        document.run(.all, on: session, presenter: nil) { continuation.resume() }
    }
    return document.results.last?.buffer
}

/// Approves every write and counts the questions.
private final class ApprovesAll: WritePrompter, @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0
    var count: Int { lock.withLock { asked } }

    func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        lock.withLock { asked += 1 }
        return .approved(typed: prompt.expectedTypedName)
    }
}

/// Approves every write after `meanwhile`, which runs while the question is
/// open.
private struct ApprovesAfterwards: WritePrompter {
    let meanwhile: @Sendable () async -> Void

    func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        await meanwhile()
        return .approved(typed: prompt.expectedTypedName)
    }
}

/// Runs `sql` as another window does. Returns what it ended with, empty when
/// it ran.
private func outcome(of sql: String, on session: Session) async -> String {
    do {
        for try await _ in QueryService.execute(sql, on: session) {}
        return ""
    } catch {
        return error.localizedDescription
    }
}

/// Gives each test its own `SSHNetwork`: a wake that one test reports would
/// otherwise make the tunnels of the others try again too.
private struct OwnNetwork: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        try await SSHNetwork.$current.withValue(SSHNetwork(watchingTheSystem: false)) { try await function() }
    }
}

@MainActor
@Suite("SSH reconnect in the workspace", .timeLimit(.minutes(5)), OwnNetwork())
struct SSHReconnectWorkspaceTests {
    /// What a watch called, and how the next reopening ends.
    @MainActor
    private final class Calls {
        var suspends = 0
        var reopens = 0
        var forgets = 0
        var asked: [any Error] = []
        var failure: (any Error)?
        var loss = SessionLoss()

        func watch(_ tunnel: SSHTunnel) -> TunnelWatch {
            TunnelWatch(tunnel, suspend: {
                self.suspends += 1
                return self.loss
            }, reopen: {
                self.reopens += 1
                if let failure = self.failure { throw failure }
            }, forget: {
                self.forgets += 1
            }, ask: {
                self.asked.append($0)
                return true
            })
        }
    }

    private func openTunnel(to server: LoopbackSSHServer, knownHosts: KnownHostsStore) async throws -> SSHTunnel {
        try await SSHTunnel.open(
            SSHConfig(
                host: "127.0.0.1", port: server.port,
                username: LoopbackSSHServer.username, password: LoopbackSSHServer.password, acceptsNewHostKeys: true),
            targetHost: "db.test", targetPort: 5432, knownHosts: knownHosts)
    }

    @Test func aDropSuspendsOnceAndTheReturnReopensOnce() async throws {
        let knownHosts = TemporaryKnownHosts()
        defer { knownHosts.remove() }
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)
        let calls = Calls()
        calls.loss = SessionLoss(hadTransaction: true)
        let watch = calls.watch(tunnel)

        await server.close()
        try await wait(for: watch, isDown)
        #expect(calls.suspends == 1)
        #expect(calls.reopens == 0)
        // A failed try changes the status, not what was lost.
        watch.tryNow()
        try await until { tunnel.lastError != nil }
        // It asked nothing, so what was typed for it is of no more use.
        try await until { await MainActor.run { calls.forgets == 1 } }
        let back = try await LoopbackSSHServer.start(hostKey: server.hostKey, port: server.port)
        watch.tryNow()
        try await wait(for: watch) { $0 == .connected }
        #expect(calls.suspends == 1)
        #expect(calls.reopens == 1)
        #expect(watch.loss.hadTransaction)
        watch.dismissLoss()
        #expect(watch.loss.isNothing)
        #expect(calls.asked.isEmpty)

        watch.end()
        await tunnel.close()
        await back.close()
    }

    /// What was lost stays on screen until somebody dismisses it.
    @Test func aSecondDropKeepsANoticeNobodyDismissed() async throws {
        let knownHosts = TemporaryKnownHosts()
        defer { knownHosts.remove() }
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)
        let calls = Calls()
        calls.loss = SessionLoss(hadTransaction: true)
        let watch = calls.watch(tunnel)
        await server.dropConnections()
        try await until { await MainActor.run { calls.reopens == 1 && watch.state == .connected } }

        calls.loss = SessionLoss(settings: ["search_path"])
        await server.dropConnections()
        try await until { await MainActor.run { calls.reopens == 2 && watch.state == .connected } }
        #expect(watch.loss == SessionLoss(hadTransaction: true, settings: ["search_path"]))
        watch.end()
        await tunnel.close()
        await server.close()
    }

    /// After a wake the database can be reachable where it was not before.
    @Test func aDatabaseThatDidNotAnswerIsTriedAgainAfterAWake() async throws {
        let knownHosts = TemporaryKnownHosts()
        defer { knownHosts.remove() }
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)
        let calls = Calls()
        calls.failure = DriverError.connectionFailed("The database is starting up")
        let watch = calls.watch(tunnel)
        await server.dropConnections()
        try await wait(for: watch, hasFailed)
        calls.failure = nil
        SSHTunnel.macDidWake()
        try await wait(for: watch) { $0 == .connected }
        #expect(calls.reopens == 2)
        watch.end()
        await tunnel.close()
        await server.close()
    }

    /// Nobody may be there when the tunnel comes back by itself.
    @Test func aQuestionAboutTheServerIsAskedOnceThePersonTries() async throws {
        let knownHosts = TemporaryKnownHosts()
        defer { knownHosts.remove() }
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)
        let calls = Calls()
        let question = try ServerQuestionPictures.question()
        calls.failure = question
        let watch = calls.watch(tunnel)
        await server.dropConnections()
        try await wait(for: watch, hasFailed)
        #expect(watch.state == .failed(question.refusal))
        #expect(calls.asked.isEmpty)

        watch.tryNow()
        try await until { await MainActor.run { calls.asked.count == 1 } }
        #expect(calls.asked.first as? ServerQuestion == question)
        #expect(watch.state == .failed(question.refusal))
        // The answer is what the next try goes on with.
        calls.failure = nil
        watch.tryNow()
        try await wait(for: watch) { $0 == .connected }
        watch.end()
        await tunnel.close()
        await server.close()
    }

    /// The tunnel can be back before the database is.
    @Test func aDatabaseThatDoesNotAnswerIsTriedAgainByHand() async throws {
        let knownHosts = TemporaryKnownHosts()
        defer { knownHosts.remove() }
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)
        let calls = Calls()
        calls.failure = DriverError.connectionFailed("The database is starting up")
        let watch = calls.watch(tunnel)
        await server.dropConnections()
        try await wait(for: watch, hasFailed)
        #expect(tunnel.isConnected)
        #expect(calls.reopens == 1)

        calls.failure = nil
        watch.tryNow()
        try await wait(for: watch) { $0 == .connected }
        #expect(calls.reopens == 2)
        watch.end()
        await tunnel.close()
        await server.close()
    }

    @Test func aWatchThatEndedDoesNothing() async throws {
        let knownHosts = TemporaryKnownHosts()
        defer { knownHosts.remove() }
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)
        let calls = Calls()
        let (replaced, active) = (calls.watch(tunnel), calls.watch(tunnel))
        replaced.end()
        await server.close()
        try await wait(for: active, isDown)
        #expect(calls.suspends == 1)
        #expect(replaced.state == .connected)
        active.end()
        await tunnel.close()
    }

    /// A SQLite profile with an SSH tunnel: `ConnectionManager` opens the
    /// tunnel to `server`, though the driver reads the file directly.
    private func tunneledSQLite(
        _ file: URL, through server: LoopbackSSHServer, store: TemporaryStoreFile, knownHosts: TemporaryKnownHosts,
        acceptsNew: Bool = true, isReadOnly: Bool = false
    ) throws -> (WorkspaceViewModel, ConnectionProfile, ConnectionManager) {
        DriverRegistry.register(SQLiteDriver.self)
        let manager = ConnectionManager(knownHosts: knownHosts.store)
        let vm = try WorkspaceViewModel(storePath: store.path)
        vm.connectionManager = manager
        vm.tunnelKnownHosts = knownHosts.store
        vm.secretReader = { kind, _ in kind == .ssh ? LoopbackSSHServer.password : nil }
        var profile = ConnectionProfile(
            driverID: DriverID.sqlite.rawValue, name: "tunneled sqlite", filePath: file.path, host: "db.test")
        profile.sshEnabled = true
        profile.sshHost = "127.0.0.1"
        profile.sshPort = server.port
        profile.sshUsername = LoopbackSSHServer.username
        profile.sshAcceptsNewHostKeys = acceptsNew
        profile.isReadOnly = isReadOnly
        vm.save(profile: profile, secrets: ConnectionSecrets())
        return (vm, profile, manager)
    }

    private func temporaryFile(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString).sqlite")
    }

    private func makeTable(at file: URL) {
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(
            db, "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT); INSERT INTO t VALUES (1, 'a');", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
    }

    /// The tabs, their unsaved work and the session outlive the drop, and a
    /// query in a tab that was open runs with no click.
    @Test func tabsAndStagedEditsStayAndAQueryRunsAgain() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-reconnect")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        await vm.connect(profile: profile)
        #expect(vm.errorMessage == nil)
        let session = try #require(vm.session)
        let connection = session.connection.id
        vm.select(try #require(vm.objects.first { $0.name == "t" }))
        guard case .table(let table)? = vm.activeTab else {
            Issue.record("no table tab opened")
            return
        }
        await table.buffer.waitUntilFinished()
        table.pasteRows("2\tb")
        vm.newQueryTab()
        guard case .editor(let editor)? = vm.activeTab else {
            Issue.record("no editor tab opened")
            return
        }
        let tabs = vm.tabs.map(\.id)
        #expect(await result(of: "BEGIN", in: editor, on: session)?.state == .complete)

        let watch = try #require(vm.tunnelWatch)
        await server.dropConnections()
        try await until { await MainActor.run { !watch.loss.isNothing && watch.state == .connected } }
        #expect(watch.loss.hadTransaction)
        #expect(vm.session?.id == session.id)
        #expect(session.connection.id != connection)
        #expect(vm.tabs.map(\.id) == tabs)
        #expect(table.pendingCount == 1)

        // Held back once, since it may have been meant for the transaction.
        let notSent = DriverError.notSent(.transactionLost).localizedDescription
        #expect(await result(of: "SELECT name FROM t", in: editor, on: session)?.state == .failed(notSent))
        let rows = await result(of: "SELECT name FROM t", in: editor, on: session)?.rows
        #expect(rows == [[.text("a")]])
        vm.disconnect()
        #expect(vm.tunnelWatch == nil)
        await manager.closeAll()
        await server.close()
    }

    /// The connection for the routines went through the tunnel too, and the
    /// next reading opens another one.
    @Test func aTunnelOfRoutinesIsWatched() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-routines")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        // No reading of its own closes the connection meanwhile.
        vm.intelligenceEntitled = false
        await vm.connect(profile: profile)
        let session = try #require(vm.session), watch = try #require(vm.tunnelWatch), connections = vm.routineConnections
        let before = try await connections.connection(for: session), lost = session.connection.id
        // A connection that failed because of the drop is no refusal.
        await connections.noteFailure(sessionID: session.id)

        await server.dropConnections()
        try await until { await MainActor.run { session.connection.id != lost && watch.state == .connected } }
        #expect(await connections.cachedSessionCount == 0)
        let after = try await connections.connection(for: session)
        #expect(after.id != before.id)

        vm.intelligenceEntitled = true
        await vm.refreshSchemaAndWait()
        try await until { await vm.routineReadings.isEmpty }
        #expect(vm.routineOutcome == .read(isComplete: true))
        vm.disconnect()
        await manager.closeAll()
        await server.close()
    }

    /// Drops the SSH connection of a session in read-only mode, and checks
    /// that the engine itself refuses a write on the connection that comes
    /// back: the statement goes past every check of the app.
    private func expectNoWriteAfterADrop(
        connectingReadOnly isReadOnly: Bool, whileOpen: @MainActor (WorkspaceViewModel, ConnectionProfile) -> Void
    ) async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-read-only")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(
            file, through: server, store: store, knownHosts: knownHosts, isReadOnly: isReadOnly)
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        let watch = try #require(vm.tunnelWatch)
        whileOpen(vm, profile)
        #expect(vm.isReadOnlySession)

        let lost = session.connection.id
        await server.dropConnections()
        try await until { await MainActor.run { session.connection.id != lost && watch.state == .connected } }
        #expect(vm.isReadOnlySession)
        #expect(!vm.readOnlyAwaitsReconnect)
        await #expect(throws: DriverError.self) {
            for try await _ in session.connection.execute("INSERT INTO t VALUES (2, 'b')") {}
        }
        let editor = EditorDocument(title: "Query", text: "")
        #expect(await result(of: "SELECT name FROM t", in: editor, on: session)?.rows == [[.text("a")]])
        vm.disconnect()
        await manager.closeAll()
        await server.close()
    }

    @Test func aReadOnlyConnectionComesBackReadOnly() async throws {
        try await expectNoWriteAfterADrop(connectingReadOnly: true) { vm, _ in
            #expect(!vm.readOnlyAwaitsReconnect)
        }
    }

    @Test func aConnectionMadeReadOnlyWhileOpenComesBackReadOnly() async throws {
        try await expectNoWriteAfterADrop(connectingReadOnly: false) { vm, profile in
            var saved = profile
            saved.isReadOnly = true
            vm.save(profile: saved, secrets: ConnectionSecrets())
            #expect(vm.readOnlyAwaitsReconnect)
        }
    }

    /// The approval would be for nothing, and the next run would ask for it
    /// again.
    @Test func aWriteGivenWithoutAConnectionIsNotAskedAbout() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-not-asked")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        let watch = try #require(vm.tunnelWatch)
        session.tightenProtection(by: ConnectionProtection(confirmation: .everyWrite))
        let prompter = ApprovesAll()
        let editor = EditorDocument(title: "Query", text: "UPDATE t SET name = 'b' WHERE id = 1")
        @MainActor func run() async -> ResultBuffer.State? {
            await withCheckedContinuation { continuation in
                editor.run(.all, on: session, presenter: prompter) { continuation.resume() }
            }
            return editor.results.last?.buffer.state
        }
        #expect(await run() == .complete)
        #expect(prompter.count == 1)

        await server.close()
        try await wait(for: watch, isDown)
        #expect(await run() == .failed(DriverError.notSent(.connectionDown).localizedDescription))
        #expect(prompter.count == 1)
        vm.disconnect()
        await manager.closeAll()
    }

    /// The connection can be back a moment later, and the statement would be
    /// saved without the transaction it needs.
    @Test func aRunInManualModeWithoutAConnectionIsNotSentLater() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-manual")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        let transaction = vm.transaction
        transaction.autoCommit = false
        let editor = EditorDocument(title: "Query", text: "INSERT INTO t VALUES (2, 'b')")
        _ = session.suspend()
        await editor.run(.all, on: session, within: transaction, presenter: nil)
        // Refused by the run, and never given to the session.
        let refused = try #require(editor.results.last)
        #expect(refused.isRefused)
        try await manager.reopen(session)
        try await until { await MainActor.run { !editor.isRunning } }
        #expect(refused.buffer.state == .failed(DriverError.notSent(.connectionDown).localizedDescription))
        #expect(!transaction.isActive)
        #expect(await result(of: "SELECT name FROM t", in: editor, on: session)?.rows == [[.text("a")]])
        vm.disconnect()
        await manager.closeAll()
        await server.close()
    }

    /// What a run of the editor left behind.
    private struct ConfirmedRun {
        let results: [ResultBuffer.State]
        let transactionError: String?
        let isTransactionOpen: Bool
        let rows: [[BerryValue]]?
    }

    /// Runs a text that deletes the only row and then reads the table.
    /// `meanwhile` runs while the person is asked.
    private func confirmDeletion(
        isManual: Bool, after statement: String? = nil,
        meanwhile: @escaping @Sendable (Session, ConnectionManager) async -> Void
    ) async throws -> ConfirmedRun {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-confirm")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        let transaction = vm.transaction
        transaction.autoCommit = !isManual
        if let statement { #expect(await outcome(of: statement, on: session) == "") }
        session.tightenProtection(by: ConnectionProtection(confirmation: .everyWrite))

        let editor = EditorDocument(title: "Query", text: "DELETE FROM t WHERE id = 1;\nSELECT name FROM t")
        let prompter = ApprovesAfterwards { await meanwhile(session, manager) }
        if isManual {
            await editor.run(.all, on: session, within: transaction, presenter: prompter)
            try await until { await MainActor.run { !editor.isRunning } }
        } else {
            await withCheckedContinuation { continuation in
                editor.run(.all, on: session, presenter: prompter) { continuation.resume() }
            }
        }
        let left = await result(of: "SELECT name FROM t", in: EditorDocument(title: "Rows", text: ""), on: session)
        let run = ConfirmedRun(
            results: editor.results.map { $0.buffer.state }, transactionError: transaction.lastError,
            isTransactionOpen: transaction.isActive, rows: left?.rows
        )
        vm.disconnect()
        await manager.closeAll()
        await server.close()
        return run
    }

    /// The question was about the connection that was there, with its
    /// transaction. Another window can have been told of the loss, and the
    /// confirmed run is refused all the same.
    @Test(arguments: [false, true])
    func aRunConfirmedForALostConnectionIsNotSent(isManual: Bool) async throws {
        let told = OSAllocatedUnfairLock<[String]>(initialState: [])
        let run = try await confirmDeletion(isManual: isManual, after: "BEGIN") { session, manager in
            _ = session.suspend()
            try? await manager.reopen(session)
            for _ in 0..<2 {
                let message = await outcome(of: "SELECT 1", on: session)
                told.withLock { $0.append(message) }
            }
        }
        let messages = told.withLock { $0 }
        let notSent = DriverError.notSent(.connectionDown).localizedDescription
        #expect(messages == [DriverError.notSent(.transactionLost).localizedDescription, ""])
        // In manual mode its BEGIN was refused, so no statement was given.
        #expect(run.results == (isManual ? [] : [.failed(notSent)]))
        #expect(run.transactionError == (isManual ? notSent : nil))
        #expect(!run.isTransactionOpen)
        #expect(run.rows == [[.text("a")]])
    }

    /// Without a loss the run goes on once it is confirmed. While it is not,
    /// others can use the connection.
    @Test(arguments: [false, true])
    func aRunConfirmedForTheSameConnectionIsSent(isManual: Bool) async throws {
        let told = OSAllocatedUnfairLock<[String]>(initialState: [])
        let run = try await confirmDeletion(isManual: isManual) { session, _ in
            let message = await outcome(of: "SELECT 1", on: session)
            told.withLock { $0.append(message) }
        }
        let messages = told.withLock { $0 }
        #expect(messages == [""])
        #expect(run.results == [.complete, .complete])
        #expect(run.isTransactionOpen == isManual)
        #expect(run.rows == [])
    }

    // MARK: Closing the window

    /// Otherwise its route signs in again after every drop, for a window that
    /// nobody can see. Another window on the same servers keeps the route.
    @Test func aClosedWindowGivesUpItsTunnelAndNoOther() async throws {
        let (store, otherStore) = (TemporaryStoreFile(), TemporaryStoreFile())
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-closed-window")
        defer {
            store.remove()
            otherStore.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (closing, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        let staying = try WorkspaceViewModel(storePath: otherStore.path)
        staying.connectionManager = manager
        staying.tunnelKnownHosts = knownHosts.store
        staying.secretReader = closing.secretReader
        staying.save(profile: profile, secrets: ConnectionSecrets())
        await closing.connect(profile: profile)
        await staying.connect(profile: profile)
        #expect(await manager.openSessionCount == 2)

        closing.closeWorkspace()
        #expect(closing.tunnelWatch == nil)
        try await until { await manager.openSessionCount == 1 }
        let watch = try #require(staying.tunnelWatch)
        let connection = staying.session?.connection.id
        await server.dropConnections()
        try await until { await MainActor.run { staying.session?.connection.id != connection && watch.state == .connected } }

        staying.closeWorkspace()
        try await until { await manager.openSessionCount == 0 && server.openConnections == 0 }
        let signIns = server.signInRequests
        SSHTunnel.macDidWake()
        #expect(server.signInRequests == signIns)
        await server.close()
    }

    /// Nor may the connect of a window that was closed meanwhile leave one.
    @Test func aWindowClosedWhileItConnectsKeepsNoTunnel() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-closed-early")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        vm.closeWorkspace()
        await vm.connect(profile: profile)
        #expect(server.signInRequests > 0)
        #expect(vm.tunnelWatch == nil)
        try await until { await manager.openSessionCount == 0 && server.openConnections == 0 }
        await server.close()
    }

    /// What is being saved is not cut off with the window.
    @Test func aClosedWindowKeepsItsTunnelUntilAnImportIsDone() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-closed-import")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let running = Task {
            defer { start.finish() }
            _ = try await TransactionScope.run(on: session, options: .init(work: .csvImport)) { scope in
                start.finish()
                for await _ in released {}
                _ = try await scope.run("INSERT INTO t VALUES (2, 'b')")
                return ((), .commit)
            }
        }
        for await _ in started {}
        vm.closeWorkspace()
        await vm.closingGraphWork?.value
        #expect(await manager.openSessionCount == 1)
        release.finish()
        try await running.value
        try await until { await manager.openSessionCount == 0 && server.openConnections == 0 }

        let other = try await SQLiteDriver().connect(.sqlite(path: file.path))
        var names: [[BerryValue]] = []
        for try await event in other.execute("SELECT name FROM t ORDER BY id") {
            if case .rows(let rows) = event { names += rows }
        }
        await other.close()
        #expect(names == [[.text("a")], [.text("b")]])
        await server.close()
    }

    /// The window connects while the SSH connection drops and comes back.
    @Test func aDropDuringTheConnectIsMadeGood() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-drop-connecting")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        var replaced = false
        vm.beforeReadingNewSchema = { [unowned vm] in
            guard let session = vm.session, let watch = vm.tunnelWatch else { return }
            let connection = session.connection.id
            await server.dropConnections()
            try? await until { session.connection.id != connection }
            try? await wait(for: watch) { $0 == .connected }
            replaced = session.connection.id != connection
        }
        await vm.connect(profile: profile)
        #expect(replaced)
        #expect(vm.errorMessage == nil)
        #expect(vm.objects.contains { $0.name == "t" })
        let session = try #require(vm.session)
        let editor = EditorDocument(title: "Query", text: "")
        #expect(await result(of: "SELECT name FROM t", in: editor, on: session)?.rows == [[.text("a")]])
        vm.disconnect()
        await manager.closeAll()
        await server.close()
    }

    /// Another key ends the tries. The person is shown both keys on the way
    /// back, and the open connection goes on once they agree.
    @Test func aChangedHostKeyStopsAndAsksAndThenGoesOn() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-host-key")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        let watch = try #require(vm.tunnelWatch)
        let trusted = knownHosts.store.storedFingerprint(host: "127.0.0.1", port: server.port)

        await server.close()
        try await wait(for: watch, isDown)
        let other = try await LoopbackSSHServer.start(port: server.port)
        try await wait(for: watch, hasStopped)
        #expect(other.signInRequests == 0)
        #expect(vm.hostKeyQuestion == nil)
        #expect(knownHosts.store.storedFingerprint(host: "127.0.0.1", port: server.port) == trusted)

        watch.tryNow()
        let question = try #require(vm.hostKeyQuestion)
        #expect(question.trusted == trusted)
        #expect(question.fingerprint != trusted)
        #expect(hasStopped(watch.state))
        vm.continueSSH(try #require(vm.admitHostKey(question)))
        try await wait(for: watch) { $0 == .connected }
        #expect(vm.session?.id == session.id)
        vm.disconnect()
        await manager.closeAll()
        await other.close()
    }

    /// The first click asks, also where the connection trusts new servers
    /// without asking.
    @Test func aServerTakenOffTheListWhileConnectedIsAskedAboutAfterADrop() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-removed-server")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        await vm.connect(profile: profile)
        let watch = try #require(vm.tunnelWatch)
        let signIns = server.signInRequests
        knownHosts.store.remove(host: "127.0.0.1", port: server.port)

        await server.dropConnections()
        try await wait(for: watch, hasStopped)
        #expect(server.signInRequests == signIns)
        #expect(vm.hostKeyQuestion == nil)
        watch.tryNow()
        let question = try #require(vm.hostKeyQuestion)
        #expect(question.trusted == nil)
        #expect(vm.askedConnectionName == profile.name)
        #expect(knownHosts.store.storedFingerprint(host: "127.0.0.1", port: server.port) == nil)

        vm.continueSSH(try #require(vm.admitHostKey(question)))
        try await wait(for: watch) { $0 == .connected }
        vm.disconnect()
        await manager.closeAll()
        await server.close()
    }

    /// Refusing leaves nothing behind; agreeing connects.
    @Test func aNewServerIsAskedAboutBeforeAnythingIsSent() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-new-server")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        makeTable(at: file)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(
            file, through: server, store: store, knownHosts: knownHosts, acceptsNew: false)
        await vm.connect(profile: profile)
        #expect(vm.hostKeyQuestion?.server == "127.0.0.1:\(server.port)")
        #expect(vm.hostKeyQuestion?.keyType == "ED25519")
        vm.dismissHostKeyQuestion()
        #expect(vm.session == nil)
        #expect(server.signInRequests == 0)
        #expect(knownHosts.store.trustedServers().isEmpty)

        await vm.connect(profile: profile)
        let question = try #require(vm.hostKeyQuestion)
        // While the key cannot be saved, the question stays with the reason.
        try Data([0xFF, 0xFE]).write(to: knownHosts.url)
        #expect(vm.admitHostKey(question) == nil)
        #expect(vm.hostKeyQuestion == question)
        #expect(vm.hostKeyProblem?.contains(knownHosts.url.path) == true)
        knownHosts.remove()
        await vm.connect(profile: try #require(vm.admitHostKey(question)))
        #expect(vm.session != nil)
        #expect(vm.hostKeyQuestion == nil)
        vm.disconnect()
        await manager.closeAll()
        await server.close()
    }

    /// The same question for a SQL database, a search store and Redis, when
    /// connecting and in Test Connection. No database answers here: the
    /// question comes before one is reached, and does not come back.
    @Test(arguments: [DriverID.postgres, .qdrant, .redis])
    func everyKindOfDatabaseAsksTheSameQuestion(driver: DriverID) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DataSourceRegistry.register(QdrantDriver.self)
        KeyValueRegistry.register(RedisDriver.self)
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        defer { store.remove(); knownHosts.remove() }
        let server = try await LoopbackSSHServer.start()
        let vm = try WorkspaceViewModel(storePath: store.path)
        vm.connectionManager = ConnectionManager(knownHosts: knownHosts.store)
        vm.tunnelKnownHosts = knownHosts.store
        vm.secretReader = { kind, _ in kind == .ssh ? LoopbackSSHServer.password : nil }
        var profile = ConnectionProfile(
            driverID: driver.rawValue, name: "new server", host: "db.test", port: 1, username: "u", database: "d",
            tlsMode: TLSMode.disable.rawValue)
        profile.sshEnabled = true
        profile.sshHost = "127.0.0.1"
        profile.sshPort = server.port
        profile.sshUsername = LoopbackSSHServer.username
        vm.save(profile: profile, secrets: ConnectionSecrets())

        let report = await vm.testConnection(profile.makeConfig(password: nil, sshPassword: LoopbackSSHServer.password))
        #expect(!report.succeeded)
        #expect(report.hostKey?.server == "127.0.0.1:\(server.port)")
        await vm.connect(profile: profile)
        #expect(vm.hostKeyQuestion == report.hostKey)
        #expect(server.signInRequests == 0)
        let question = try #require(vm.hostKeyQuestion)
        await vm.connect(profile: try #require(vm.admitHostKey(question)))
        #expect(vm.hostKeyQuestion == nil)
        #expect(server.signInRequests > 0)
        vm.disconnect()
        await server.close()
    }

    /// A connect that opened its session and then failed reading the schema
    /// closes that session and its tunnel.
    @Test func aFailedSQLConnectLeavesNoOpenSession() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let notADatabase = temporaryFile("berry-not-a-database")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: notADatabase)
        }
        try Data(repeating: 0x42, count: 4096).write(to: notADatabase)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(notADatabase, through: server, store: store, knownHosts: knownHosts)

        await vm.connect(profile: profile)
        #expect(vm.errorMessage != nil)
        #expect(vm.session == nil)
        #expect(await manager.openSessionCount == 0)
        // The server sees the closed connection a moment after the client.
        let deadline = ContinuousClock.now + .seconds(240)
        while server.openConnections > 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(server.openConnections == 0)
        await manager.closeAll()
        await server.close()
    }

    /// A table tab's staged rows are not kept anywhere a reconnect reads
    /// back.
    @Test func aTableWithPendingEditsIsLostOnReconnect() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let store = TemporaryStoreFile()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-pending-\(UUID().uuidString).sqlite")
        defer {
            store.remove()
            try? FileManager.default.removeItem(at: file)
        }
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT); INSERT INTO t VALUES (1, 'a');", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let vm = try WorkspaceViewModel(storePath: store.path)

        await vm.openSQLiteFile(at: file)
        #expect(vm.errorMessage == nil)
        let table = try #require(vm.objects.first { $0.kind == .table && $0.name == "t" })
        vm.select(table)
        guard case .table(let state) = vm.activeTab else {
            Issue.record("no table tab opened")
            return
        }
        await state.buffer.waitUntilFinished()
        #expect(vm.unsavedWork(before: .reconnecting).items.isEmpty)
        state.pasteRows("2\tb")
        #expect(state.pendingCount == 1)
        #expect(vm.unsavedWork(before: .reconnecting).items == [.rowChanges(count: 1, in: "t")])
        vm.disconnect()
    }

    /// A file's editor keeps its text on disk only once saved, and every
    /// connect path closes all tabs.
    @Test func aChangedFileTabIsLostOnReconnect() async throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let vm = try WorkspaceViewModel(storePath: store.path)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-reconnect-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }
        try "SELECT 1;".write(to: file, atomically: true, encoding: .utf8)

        let document = try #require(try await vm.openSQLFile(at: file, bypassLargeCheck: true))
        #expect(vm.unsavedWork(before: .reconnecting).items.isEmpty)
        document.text = "SELECT 2;"
        #expect(vm.unsavedWork(before: .reconnecting).items == [.text(of: file.lastPathComponent)])
    }
}

/// A reconnect on each connect path, through an SSH server in this process
/// that relays to a database server of `Tests/docker/compose.yml`.
@MainActor
@Suite("SSH reconnect on each connect path", .serialized, .timeLimit(.minutes(5)))
struct SSHReconnectConnectPathTests {
    private static let target = "db.test"

    /// Connects, runs `before`, takes the SSH server away and brings it back,
    /// and runs `after` on the connection that came back by itself.
    private func exercise(
        _ base: ConnectionProfile, targetPort: Int, databasePort: Int, databasePassword: String?,
        before: (WorkspaceViewModel) async throws -> Void,
        whileDown: (WorkspaceViewModel) async throws -> Void,
        after: (WorkspaceViewModel) async throws -> Void
    ) async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        defer { store.remove(); knownHosts.remove() }
        let vm = try WorkspaceViewModel(storePath: store.path)
        vm.connectionManager = ConnectionManager(knownHosts: knownHosts.store)
        vm.tunnelKnownHosts = knownHosts.store
        vm.secretReader = { kind, _ in
            switch kind {
            case .database: databasePassword
            case .ssh: LoopbackSSHServer.password
            default: nil
            }
        }
        let routes = ["\(Self.target):\(targetPort)": databasePort]
        let first = try await LoopbackSSHServer.start(routes: routes)
        var profile = base
        profile.sshEnabled = true
        profile.sshHost = "127.0.0.1"
        profile.sshPort = first.port
        profile.sshUsername = LoopbackSSHServer.username
        profile.sshAcceptsNewHostKeys = true
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.connect(profile: profile)
        #expect(vm.errorMessage == nil)
        try await before(vm)
        let watch = try #require(vm.tunnelWatch)
        let port = watch.tunnel.localPort

        await first.close()
        try await wait(for: watch, isDown)
        try await whileDown(vm)
        let second = try await LoopbackSSHServer.start(hostKey: first.hostKey, routes: routes, port: first.port)
        try await wait(for: watch) { $0 == .connected }
        #expect(vm.tunnelWatch === watch)
        #expect(watch.tunnel.localPort == port)
        try await after(vm)

        vm.disconnect()
        await second.close()
    }

    @Test(.enabled(if: TestServer.postgres != nil))
    func aSQLDatabaseComesBack() async throws {
        DriverRegistry.register(PostgresDriver.self)
        let server = try #require(TestServer.postgres)
        let profile = ConnectionProfile(
            driverID: DriverID.postgres.rawValue, name: "tunneled-postgres", host: Self.target, port: 5432,
            username: server.username, database: server.database, tlsMode: TLSMode.disable.rawValue)
        let editor = EditorDocument(title: "Query", text: "")
        var interrupted: Task<ResultBuffer?, Never>?
        try await exercise(profile, targetPort: 5432, databasePort: server.port, databasePassword: server.password) { vm in
            let session = try #require(vm.session)
            #expect(await result(of: "SET statement_timeout = 600000", in: editor, on: session)?.state == .complete)
            let sleeper = EditorDocument(title: "Query", text: "")
            interrupted = Task { await result(of: "SELECT pg_sleep(600)", in: sleeper, on: session) }
            try await until { await MainActor.run { sleeper.isRunning && sleeper.results.last?.buffer.state == .running } }
        } whileDown: { vm in
            let running = await interrupted?.value?.state
            guard case .failed? = running else {
                Issue.record("the statement ended as \(String(describing: running))")
                return
            }
            let session = try #require(vm.session)
            let notSent = DriverError.notSent(.connectionDown).localizedDescription
            #expect(await result(of: "SELECT 1", in: editor, on: session)?.state == .failed(notSent))
        } after: { vm in
            #expect(vm.tunnelWatch?.loss.settings == ["statement_timeout"])
            let session = try #require(vm.session)
            #expect(await result(of: "SELECT 1", in: editor, on: session)?.rowCount == 1)
        }
    }

    @Test(.enabled(if: QdrantTestServer.qdrant != nil))
    func aSearchStoreComesBack() async throws {
        DataSourceRegistry.register(QdrantDriver.self)
        let server = try #require(QdrantTestServer.qdrant)
        let profile = ConnectionProfile(
            driverID: DriverID.qdrant.rawValue, name: "tunneled-qdrant", host: Self.target, port: 6333,
            tlsMode: TLSMode.disable.rawValue)
        try await exercise(profile, targetPort: 6333, databasePort: server.port, databasePassword: nil) { vm in
            try await vm.refreshCollections()
        } whileDown: { vm in
            await #expect(throws: DriverError.self) { try await vm.refreshCollections() }
        } after: { vm in
            try await vm.refreshCollections()
        }
    }

    @Test(.enabled(if: RedisTestServer.redis != nil))
    func aKeyValueStoreComesBackInTheChosenDatabase() async throws {
        KeyValueRegistry.register(RedisDriver.self)
        try await exerciseKeyValueStore(ConnectionProfile(
            driverID: DriverID.redis.rawValue, name: "tunneled-redis", host: Self.target, port: 6379,
            tlsMode: TLSMode.disable.rawValue))
    }

    /// The check of the server goes through the socket of the tunnel and finds
    /// no TLS, and the driver dials the port. The tunnel protects the way, so
    /// nobody is asked.
    @Test(.enabled(if: RedisTestServer.redis != nil))
    func anAutomaticKeyValueStoreWithoutTLSComesBack() async throws {
        KeyValueRegistry.register(RedisDriver.self)
        var profile = ConnectionProfile(
            driverID: DriverID.redis.rawValue, name: "tunneled-automatic-redis", host: Self.target, port: 6379)
        profile.remember(nil)
        try #require(profile.recognition == .new)
        try await exerciseKeyValueStore(profile) { vm in
            #expect(vm.serverQuestion == nil)
            #expect(vm.savedProfile(id: profile.id)?.recognition == .known(.withoutTLS))
        }
    }

    private func exerciseKeyValueStore(
        _ profile: ConnectionProfile, whenOpen check: (WorkspaceViewModel) -> Void = { _ in }
    ) async throws {
        let server = try #require(RedisTestServer.redis)
        let name = "berry_reconnect_\(UUID().uuidString.prefix(8))"
        let key = KeyValueBytes(name)
        try await exercise(profile, targetPort: 6379, databasePort: server.port, databasePassword: nil) { vm in
            check(vm)
            #expect(await vm.selectKeyValueDatabase(3) == nil)
            #expect(await vm.writeKeyValue(.create(key: key, value: "three", ttl: 600)) == nil)
        } whileDown: { vm in
            await #expect(throws: DriverError.self) { _ = try await vm.keyValuePage(key) }
        } after: { vm in
            let found = try await vm.scanKeys(pattern: name, cursor: nil)
            #expect(found.entries.count == 1)
            #expect(await vm.writeKeyValue(.delete(key: key)) == nil)
        }
    }
}
