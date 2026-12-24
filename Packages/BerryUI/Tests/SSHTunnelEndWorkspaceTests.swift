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
import BerryTunnel
import Foundation
import SQLite3
import Testing

@testable import BerryCore
@testable import BerryUI

/// A host key store under the temporary directory, so the throwaway keys
/// of `LoopbackSSHServer` are never pinned in the app's own store.
private struct TemporaryKnownHosts {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
    var store: KnownHostsStore { KnownHostsStore(fileURL: url) }
    func remove() { try? FileManager.default.removeItem(at: url) }
}

/// Waits for the tunnel's end to reach the main queue after `cause` ends
/// it. The wait is added before `cause` runs, after the workspace's own
/// handler, and the tunnel runs handlers in the order they were added; each
/// queues a block on the main queue, which runs blocks in the order they
/// were submitted, so the workspace's report has run when this returns.
/// `close()` drops waiting handlers, so `cause` must not close the tunnel;
/// the suites' time limits end a wait that never resumes.
@MainActor
private func endReachedTheMainQueue(_ tunnel: SSHTunnel, after cause: () async -> Void) async {
    let (reached, continuation) = AsyncStream<Void>.makeStream()
    tunnel.onEnd { _ in DispatchQueue.main.async { continuation.finish() } }
    await cause()
    for await _ in reached {}
}

/// What a step that runs inside a connect saw, read once the connect is over.
@MainActor
private final class Flag {
    var value = false
}

private func openTunnel(to server: LoopbackSSHServer, knownHosts: KnownHostsStore) async throws -> SSHTunnel {
    try await SSHTunnel.open(
        SSHConfig(
            host: "127.0.0.1", port: server.port,
            username: LoopbackSSHServer.username, password: LoopbackSSHServer.password),
        targetHost: "db.test", targetPort: 5432, knownHosts: knownHosts)
}

@MainActor
@Suite("SSH tunnel end in the workspace", .timeLimit(.minutes(1)))
struct SSHTunnelEndWorkspaceTests {
    private func makeViewModel(_ store: TemporaryStoreFile) throws -> (WorkspaceViewModel, ConnectionProfile) {
        let vm = try WorkspaceViewModel(storePath: store.path)
        let profile = ConnectionProfile(driverID: DriverID.postgres.rawValue, name: "tunneled", host: "db.test")
        vm.save(profile: profile, secrets: ConnectionSecrets())
        return (vm, profile)
    }

    @Test func anEndOfTheWatchedTunnelOpensTheAlertAndReconnectReturnsTheProfile() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        defer { store.remove(); knownHosts.remove() }
        let (vm, profile) = try makeViewModel(store)
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)

        vm.watchTunnel(tunnel, profileID: profile.id)
        await endReachedTheMainQueue(tunnel) { await server.close() }

        #expect(vm.tunnelEnd == WorkspaceViewModel.TunnelEnd(
            profileID: profile.id, message: WorkspaceViewModel.TunnelEnd.message(for: .connectionClosed)))
        #expect(vm.isTunnelEndAlertPresented)
        #expect(!vm.showsTunnelEndNotice)
        #expect(vm.admitReconnectAfterTunnelEnd()?.id == profile.id)
        #expect(!vm.isTunnelEndAlertPresented)
        await tunnel.close()
    }

    /// Cancel closes the alert only: the session is still dead, so the
    /// notice with its Reconnect button stays until a reconnect or a
    /// disconnect.
    @Test func cancelLeavesTheNoticeUntilDisconnect() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        defer { store.remove(); knownHosts.remove() }
        let (vm, profile) = try makeViewModel(store)
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)
        vm.watchTunnel(tunnel, profileID: profile.id)
        await endReachedTheMainQueue(tunnel) { await server.close() }

        vm.dismissTunnelEndAlert()
        #expect(!vm.isTunnelEndAlertPresented)
        #expect(vm.tunnelEnd?.profileID == profile.id)
        #expect(vm.showsTunnelEndNotice)
        #expect(vm.admitReconnectAfterTunnelEnd()?.id == profile.id)

        vm.disconnect()
        #expect(vm.tunnelEnd == nil)
        #expect(!vm.showsTunnelEndNotice)
        await tunnel.close()
    }

    @Test func anEndOfAReplacedTunnelIsIgnored() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        defer { store.remove(); knownHosts.remove() }
        let (vm, profile) = try makeViewModel(store)
        let replacedServer = try await LoopbackSSHServer.start()
        let activeServer = try await LoopbackSSHServer.start()
        let replaced = try await openTunnel(to: replacedServer, knownHosts: knownHosts.store)
        let active = try await openTunnel(to: activeServer, knownHosts: knownHosts.store)

        vm.watchTunnel(replaced, profileID: profile.id)
        vm.watchTunnel(active, profileID: profile.id)
        await endReachedTheMainQueue(replaced) { await replacedServer.close() }
        #expect(vm.tunnelEnd == nil)

        await endReachedTheMainQueue(active) { await activeServer.close() }
        #expect(vm.tunnelEnd?.profileID == profile.id)
        await replaced.close()
        await active.close()
    }

    /// A path that a regular file stands in for, so the sample database's
    /// folder cannot be created under it and `openSampleDatabase` returns
    /// before it replaces the session.
    private func unusableDataDirectory() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-not-a-folder-\(UUID().uuidString)")
        try Data().write(to: file)
        return file
    }

    /// A connect that has not yet replaced the session leaves its tunnel
    /// watched: an end then is kept without the alert, the notice waits
    /// for the connect, and a connect that returns without replacing the
    /// session leaves the notice to say the session is dead.
    @Test func anEndDuringAConnectWaitsForTheConnect() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let unusable = try unusableDataDirectory()
        defer { store.remove(); knownHosts.remove(); try? FileManager.default.removeItem(at: unusable) }
        let (vm, profile) = try makeViewModel(store)
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)
        vm.watchTunnel(tunnel, profileID: profile.id)

        #expect(vm.beginConnect())
        await endReachedTheMainQueue(tunnel) { await server.close() }
        #expect(vm.tunnelEnd?.profileID == profile.id)
        #expect(!vm.isTunnelEndAlertPresented)
        #expect(!vm.showsTunnelEndNotice)

        await vm.openSampleDatabase(dataDirectory: unusable, alreadyBegun: true)
        #expect(vm.errorMessage != nil)
        #expect(vm.tunnelEnd?.profileID == profile.id)
        #expect(vm.showsTunnelEndNotice)
        await tunnel.close()
    }

    /// A connect that returned without replacing the session leaves its
    /// tunnel watched, so that tunnel's later end is still reported.
    @Test func anEndAfterAConnectThatKeptTheSessionIsReported() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let unusable = try unusableDataDirectory()
        defer { store.remove(); knownHosts.remove(); try? FileManager.default.removeItem(at: unusable) }
        let (vm, profile) = try makeViewModel(store)
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)
        vm.watchTunnel(tunnel, profileID: profile.id)

        await vm.openSampleDatabase(dataDirectory: unusable)
        #expect(vm.errorMessage != nil)
        #expect(!vm.isConnecting)
        await endReachedTheMainQueue(tunnel) { await server.close() }
        #expect(vm.tunnelEnd?.profileID == profile.id)
        #expect(vm.isTunnelEndAlertPresented)
        await tunnel.close()
    }

    @Test func anEndAfterDisconnectIsIgnored() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        defer { store.remove(); knownHosts.remove() }
        let (vm, profile) = try makeViewModel(store)
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await openTunnel(to: server, knownHosts: knownHosts.store)
        vm.watchTunnel(tunnel, profileID: profile.id)

        vm.disconnect()
        await endReachedTheMainQueue(tunnel) { await server.close() }
        #expect(vm.tunnelEnd == nil)
        await tunnel.close()
    }

    /// A SQLite profile with an SSH tunnel: `ConnectionManager` opens the
    /// tunnel to `server`, though the driver reads the file directly, so
    /// the tunnel can end while the schema still reads.
    private func tunneledSQLite(
        _ file: URL, through server: LoopbackSSHServer, store: TemporaryStoreFile, knownHosts: TemporaryKnownHosts
    ) throws -> (WorkspaceViewModel, ConnectionProfile, ConnectionManager) {
        DriverRegistry.register(SQLiteDriver.self)
        let manager = ConnectionManager(knownHosts: knownHosts.store)
        let vm = try WorkspaceViewModel(storePath: store.path)
        vm.connectionManager = manager
        vm.secretReader = { kind, _ in kind == .ssh ? LoopbackSSHServer.password : nil }
        var profile = ConnectionProfile(
            driverID: DriverID.sqlite.rawValue, name: "tunneled sqlite", filePath: file.path, host: "db.test")
        profile.sshEnabled = true
        profile.sshHost = "127.0.0.1"
        profile.sshPort = server.port
        profile.sshUsername = LoopbackSSHServer.username
        vm.save(profile: profile, secrets: ConnectionSecrets())
        return (vm, profile, manager)
    }

    private func temporaryFile(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString).sqlite")
    }

    /// Ends the new session's tunnel through `server` at the point the SQL
    /// path reads the schema, while the connect still runs.
    private func endTheNewTunnelBeforeTheSchemaRead(
        of vm: WorkspaceViewModel, through server: LoopbackSSHServer
    ) -> Flag {
        let ended = Flag()
        vm.beforeReadingNewSchema = { [weak vm] in
            guard let tunnel = vm?.session?.tunnel else {
                Issue.record("no tunnel on the new session")
                return
            }
            await endReachedTheMainQueue(tunnel) { await server.close() }
            ended.value = true
        }
        return ended
    }

    /// The tunnel of the session a connect has just opened is no session a
    /// later step of that connect replaces: once the connect is over, the
    /// alert says the new session is dead. It waits for the connect, whose
    /// Reconnect would find a connect already running.
    @Test func anEndOfTheNewTunnelDuringTheSchemaReadOpensTheAlertOnceTheConnectEnds() async throws {
        let store = TemporaryStoreFile()
        let knownHosts = TemporaryKnownHosts()
        let file = temporaryFile("berry-new-tunnel")
        defer {
            store.remove()
            knownHosts.remove()
            try? FileManager.default.removeItem(at: file)
        }
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TABLE t (id INTEGER PRIMARY KEY);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile, manager) = try tunneledSQLite(file, through: server, store: store, knownHosts: knownHosts)
        let ended = endTheNewTunnelBeforeTheSchemaRead(of: vm, through: server)
        let alertWhileConnecting = Flag()
        let installed = vm.beforeReadingNewSchema
        vm.beforeReadingNewSchema = { [weak vm] in
            await installed()
            alertWhileConnecting.value = vm?.isTunnelEndAlertPresented ?? false
        }

        await vm.connect(profile: profile)
        #expect(ended.value)
        #expect(!alertWhileConnecting.value)
        #expect(vm.errorMessage == nil)
        #expect(vm.session != nil)
        #expect(vm.tunnelEnd?.profileID == profile.id)
        #expect(vm.isTunnelEndAlertPresented)
        #expect(!vm.showsTunnelEndNotice)
        vm.disconnect()
        await manager.closeAll()
    }

    /// The SQL path watches the tunnel before it reads the schema, and here
    /// the tunnel ends then; the read fails on a SQLite file that is not a
    /// database. The failed connect drops the session, so that end must
    /// raise no alert and leave no notice.
    @Test func anEndOfAConnectThatThenFailsIsDropped() async throws {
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
        let (vm, _, manager) = try tunneledSQLite(notADatabase, through: server, store: store, knownHosts: knownHosts)
        let profile = try #require(vm.profiles.first { $0.filePath == notADatabase.path })
        let ended = endTheNewTunnelBeforeTheSchemaRead(of: vm, through: server)

        await vm.connect(profile: profile)
        #expect(ended.value)
        #expect(vm.errorMessage != nil)
        #expect(vm.session == nil)
        #expect(vm.tunnelEnd == nil)
        #expect(!vm.isTunnelEndAlertPresented)
        #expect(!vm.showsTunnelEndNotice)
        await manager.closeAll()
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
        let deadline = ContinuousClock.now + .seconds(5)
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

/// Each connect path, through an SSH server in this process that relays to
/// a database server of `Tests/docker/compose.yml`: the tunnel's end is
/// reported for the active connection, held back from the alert while a
/// connect that may replace that connection runs, and dropped once that
/// connect replaces the session.
@MainActor
@Suite("SSH tunnel end on each connect path", .serialized, .timeLimit(.minutes(2)))
struct SSHTunnelEndConnectPathTests {
    private static let target = "db.test"

    private func activeTunnel(_ vm: WorkspaceViewModel) -> SSHTunnel? {
        vm.session?.tunnel ?? vm.dataSourceSession?.tunnel ?? vm.keyValueSession?.tunnel
    }

    /// Connects, ends the tunnel, reconnects, then ends the new tunnel
    /// while another reconnect is under way.
    private func exercise(
        _ base: ConnectionProfile, targetPort: Int, databasePort: Int, databasePassword: String?,
        whileConnected: (WorkspaceViewModel) async throws -> Void = { _ in },
        afterReconnect: (WorkspaceViewModel) -> Void = { _ in }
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
        func through(_ server: LoopbackSSHServer) -> ConnectionProfile {
            var profile = base
            profile.sshEnabled = true
            profile.sshHost = "127.0.0.1"
            profile.sshPort = server.port
            profile.sshUsername = LoopbackSSHServer.username
            return profile
        }
        vm.save(profile: base, secrets: ConnectionSecrets())

        let first = try await LoopbackSSHServer.start(routes: routes)
        await vm.connect(profile: through(first))
        #expect(vm.errorMessage == nil)
        let firstTunnel = try #require(activeTunnel(vm))
        try await whileConnected(vm)
        await endReachedTheMainQueue(firstTunnel) { await first.close() }
        #expect(vm.tunnelEnd?.profileID == base.id)
        #expect(vm.admitReconnectAfterTunnelEnd()?.id == base.id)

        let second = try await LoopbackSSHServer.start(routes: routes)
        await vm.connect(profile: through(second))
        #expect(vm.errorMessage == nil)
        #expect(vm.tunnelEnd == nil)
        let secondTunnel = try #require(activeTunnel(vm))
        #expect(secondTunnel !== firstTunnel)
        afterReconnect(vm)

        // The tunnel ends after the Reconnect tap began the attempt but
        // before the attempt closed the old session.
        #expect(vm.beginConnect())
        await endReachedTheMainQueue(secondTunnel) { await second.close() }
        #expect(vm.tunnelEnd?.profileID == base.id)
        #expect(!vm.isTunnelEndAlertPresented)
        let third = try await LoopbackSSHServer.start(routes: routes)
        await vm.connect(profile: through(third), alreadyBegun: true)
        #expect(vm.errorMessage == nil)
        #expect(activeTunnel(vm) !== secondTunnel)
        #expect(vm.tunnelEnd == nil)
        #expect(!vm.showsTunnelEndNotice)

        vm.disconnect()
        await third.close()
    }

    @Test(.enabled(if: TestServer.postgres != nil))
    func tunnelEndOnTheSQLConnectPath() async throws {
        DriverRegistry.register(PostgresDriver.self)
        let server = try #require(TestServer.postgres)
        let profile = ConnectionProfile(
            driverID: DriverID.postgres.rawValue, name: "tunneled-postgres", host: Self.target, port: 5432,
            username: server.username, database: server.database, tlsMode: TLSMode.disable.rawValue)
        try await exercise(profile, targetPort: 5432, databasePort: server.port, databasePassword: server.password) { vm in
            // The SQL path restores an editor's own text from the store,
            // so only the changed file tab counts.
            vm.newQueryTab()
            guard case .editor(let scratch) = vm.activeTab else {
                Issue.record("no editor tab opened")
                return
            }
            scratch.text = "SELECT 1;"
            #expect(vm.unsavedWork(before: .reconnecting).items.isEmpty)
        } afterReconnect: { vm in
            // The editor saves its text only 800 ms after the last change,
            // and nothing waited for that here.
            let texts = vm.tabs.compactMap { tab -> String? in
                if case .editor(let document) = tab { document.text } else { nil }
            }
            #expect(texts == ["SELECT 1;"])
        }
    }

    @Test(.enabled(if: QdrantTestServer.qdrant != nil))
    func tunnelEndOnTheDataSourceConnectPath() async throws {
        DataSourceRegistry.register(QdrantDriver.self)
        let server = try #require(QdrantTestServer.qdrant)
        let profile = ConnectionProfile(
            driverID: DriverID.qdrant.rawValue, name: "tunneled-qdrant", host: Self.target, port: 6333,
            tlsMode: TLSMode.disable.rawValue)
        try await exercise(profile, targetPort: 6333, databasePort: server.port, databasePassword: nil)
    }

    @Test(.enabled(if: RedisTestServer.redis != nil))
    func tunnelEndOnTheKeyValueConnectPath() async throws {
        KeyValueRegistry.register(RedisDriver.self)
        let server = try #require(RedisTestServer.redis)
        let profile = ConnectionProfile(
            driverID: DriverID.redis.rawValue, name: "tunneled-redis", host: Self.target, port: 6379,
            tlsMode: TLSMode.disable.rawValue)
        try await exercise(profile, targetPort: 6379, databasePort: server.port, databasePassword: nil)
    }
}
