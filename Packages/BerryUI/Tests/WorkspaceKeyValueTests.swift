import BerryCore
import BerryDriverKit
import BerryDriverRedis
import BerryDriverSQLite
import BerryDriverTestKit
import BerryKeyValueKit
import BerryStore
import Darwin
import Foundation
import Testing

@testable import BerryUI

/// An ephemeral loopback port bound without listening, so no other process
/// can claim it while this is alive. On macOS a connection to it is not
/// refused: each attempt times out with ETIMEDOUT after about 8 seconds
/// (observed on macOS 26.6), the same as a server that never answers.
private final class UnansweredLoopbackPort {
    struct ReservationFailed: Error {
        let errno: Int32
    }

    let port: Int
    private let socketFD: Int32

    init() throws {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw ReservationFailed(errno: errno) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, length)
            }
        }
        let nameResult = bindResult != 0 ? bindResult : withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(socketFD, $0, &length)
            }
        }
        guard nameResult == 0 else {
            let failure = ReservationFailed(errno: errno)
            close(socketFD)
            throw failure
        }
        self.socketFD = socketFD
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    deinit { close(socketFD) }
}

/// `RedisConnection` bounds its first ping by `connectTimeout`, so a server
/// that never answers is reported within it; the time limits only stop a
/// regression from stalling the whole run.
@MainActor
@Suite("Workspace Redis connection test without a server", .serialized)
struct WorkspaceRedisConnectionTests {
    @Test(.timeLimit(.minutes(1)))
    func refusedConnectionReportsAConnectFailureInsteadOfAnUnregisteredDriver() async throws {
        KeyValueRegistry.register(RedisDriver.self)
        let unanswered = try UnansweredLoopbackPort()
        defer { withExtendedLifetime(unanswered) {} }

        let store = TemporaryStoreFile()
        defer { store.remove() }
        let vm = try WorkspaceViewModel(storePath: store.path)
        let report = await vm.testConnection(ConnectionConfig(
            driver: .redis, name: "refused-redis", host: "127.0.0.1",
            port: unanswered.port, tlsMode: .disable
        ))

        #expect(!report.succeeded)
        #expect(report.steps.map(\.step) == [.connect])
        #expect(report.steps.map(\.passed) == [false])
        let error = try #require(report.errorMessage)
        #expect(!error.contains("is not registered"))
        #expect(vm.keyValueSession == nil)
        #expect(vm.session == nil)
        #expect(vm.activeProfileID == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func unansweredConnectionIsReportedWithinTheConnectTimeout() async throws {
        KeyValueRegistry.register(RedisDriver.self)
        let unanswered = try UnansweredLoopbackPort()
        defer { withExtendedLifetime(unanswered) {} }
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let vm = try WorkspaceViewModel(storePath: store.path)

        let clock = ContinuousClock()
        let started = clock.now
        let report = await vm.testConnection(ConnectionConfig(
            driver: .redis, name: "refused-redis", host: "127.0.0.1",
            port: unanswered.port, tlsMode: .disable
        ))
        let elapsed = clock.now - started

        #expect(!report.succeeded)
        // Five seconds over the 10-second `connectTimeout` covers a loaded CI
        // runner; without that bound this took about 70 seconds.
        #expect(elapsed < .seconds(15), "took \(elapsed) to report")
    }
}

/// End-to-end at the `WorkspaceViewModel` level: connect → write → scan →
/// get → delete. Headless, mirrors
/// `WorkspaceMongoDataSourceTests`'s pattern for the Mongo/Qdrant side. Runs
/// against a real local Redis/Valkey server from `BERRYDB_TEST_REDIS`,
/// skipped cleanly when unset.
///
/// `RedisDriver`/`RedisConnection` require macOS 15+
/// — every test guards with `if #available` rather than annotating the
/// suite/test itself, since Swift Testing's macros reject combining `@Suite`/
/// `@Test` with `@available` directly (same constraint hit in
/// `RedisConformanceTests`).
private func tempStorePath() -> String {
    NSTemporaryDirectory() + "berry-kv-store-\(UUID().uuidString).sqlite"
}

@MainActor
// `.serialized`: both tests below call `KeyValueRegistry.register(RedisDriver.self)`,
// and the second also calls `DriverRegistry.register(SQLiteDriver.self)` —
// same shared-registry race this project already guards against elsewhere
// (see `WorkspaceGraphTests`'s matching trait).
@Suite("Workspace Redis key-value", .enabled(if: RedisTestServer.redis != nil), .serialized)
struct WorkspaceKeyValueTests {
    private var server: RedisTestServer { RedisTestServer.redis! }

    @Test func testConnectionUsesTheKeyValueDriverWithoutOpeningAWorkspaceSession() async throws {
        KeyValueRegistry.register(RedisDriver.self)
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let vm = try WorkspaceViewModel(storePath: store.path)

        let report = await vm.testConnection(ConnectionConfig(
            driver: .redis, name: "test-redis", host: server.host, port: server.port,
            tlsMode: .disable
        ))

        #expect(report.succeeded, "\(report.errorMessage ?? "")")
        #expect(report.steps.map(\.step) == [.connect, .ping])
        #expect(report.steps.map(\.passed) == [true, true])
        #expect(vm.keyValueSession == nil)
        #expect(vm.session == nil)
        #expect(vm.activeProfileID == nil)
    }

    @Test func connectWriteScanGetDeleteRoundTrip() async throws {
        guard #available(macOS 15, *) else { return }
        KeyValueRegistry.register(RedisDriver.self)

        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "redis", name: "test-redis",
            host: server.host, port: server.port,
 // The test container has no TLS listener
 // — ConnectionConfig's default (.prefer) would otherwise try
            // a TLS handshake and fail, same reasoning as RedisConformanceTests.
            tlsMode: TLSMode.disable.rawValue
        )

        await vm.connectKeyValue(profile: profile)
        #expect(vm.errorMessage == nil)
        let session = try #require(vm.keyValueSession)
        #expect(session.driverDisplayName == "Redis")

        let key: KeyValueBytes = "berry_ui_conf_\(UUID().uuidString.prefix(8))"
        let writeError = await vm.writeKeyValue(.create(key: key, value: "hello", ttl: nil))
        #expect(writeError == nil)

        var found = false
        var cursor: String?
        repeat {
            let page = try await vm.scanKeys(pattern: "\(key.display)*", cursor: cursor)
            if page.entries.contains(where: { $0.key == key && $0.type == .string }) { found = true }
            cursor = page.nextCursor
        } while cursor != nil
        #expect(found)

        let value = try await vm.keyValuePage(key).value
        #expect(value == .string("hello"))

        let deleteError = await vm.writeKeyValue(.delete(key: key), presenter: nil)
        #expect(deleteError == nil)
        let afterDelete = try await vm.keyValuePage(key).value
        #expect(afterDelete == .none)

        vm.disconnect()
        #expect(vm.keyValueSession == nil)
    }

    /// On a profile labelled production a write is confirmed first, and
    /// deleting a key asks for the key: a declined confirmation leaves the
    /// server as it was.
    @Test func writesOnAProductionProfileAskFirst() async throws {
        guard #available(macOS 15, *) else { return }
        KeyValueRegistry.register(RedisDriver.self)

        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "redis", name: "test-redis-production", envColor: "production",
            host: server.host, port: server.port,
            tlsMode: TLSMode.disable.rawValue
        )
        await vm.connectKeyValue(profile: profile)
        #expect(vm.errorMessage == nil)
        let session = try #require(vm.keyValueSession)
        #expect(session.isProduction)

        let key: KeyValueBytes = "berry_ui_gate_\(UUID().uuidString.prefix(8))"
        let set = KeyValueChangeSet.create(key: key, value: "hello", ttl: nil)

        let declinedSet = GateTestPrompter(.decline)
        #expect(await vm.writeKeyValue(set, presenter: declinedSet) != nil)
        #expect(declinedSet.levels == [.confirm(.writeOnProduction)])
        #expect(try await vm.keyValuePage(key).value == KeyValueValue.none)

        #expect(await vm.writeKeyValue(set, presenter: GateTestPrompter(.approve)) == nil)
        #expect(try await vm.keyValuePage(key).value == .string("hello"))

        let declinedDelete = GateTestPrompter(.decline)
        #expect(await vm.writeKeyValue(.delete(key: key), presenter: declinedDelete) != nil)
        #expect(declinedDelete.levels == [.typedConfirm(objectName: key.display, reason: .dropOnProduction)])
        #expect(try await vm.keyValuePage(key).value == .string("hello"))

        #expect(await vm.writeKeyValue(.delete(key: key), presenter: GateTestPrompter(.approve)) == nil)
        #expect(try await vm.keyValuePage(key).value == KeyValueValue.none)

        vm.disconnect()
    }

    /// `KeyValueSession.database` must reflect the DB actually selected at
    /// connect time (not always 0), and `selectKeyValueDatabase` must switch
    /// the connection's live database — a key written on one DB must not be
    /// visible after switching to another, and must reappear after switching
 /// back (live switcher).
    @Test func sessionTracksConnectDatabaseAndSelectKeyValueDatabaseSwitchesLive() async throws {
        guard #available(macOS 15, *) else { return }
        KeyValueRegistry.register(RedisDriver.self)

        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "redis", name: "test-redis-db-switch",
            host: server.host, port: server.port,
            database: "3",
            tlsMode: TLSMode.disable.rawValue
        )

        await vm.connectKeyValue(profile: profile)
        #expect(vm.errorMessage == nil)
        let session = try #require(vm.keyValueSession)
        #expect(session.database == 3)

        let key: KeyValueBytes = "berry_ui_db_switch_\(UUID().uuidString.prefix(8))"
        let writeError = await vm.writeKeyValue(.create(key: key, value: "on-db-3", ttl: nil))
        #expect(writeError == nil)

        let switchError = await vm.selectKeyValueDatabase(4)
        #expect(switchError == nil)
        let onOtherDB = try await vm.scanKeys(pattern: "\(key.display)*", cursor: nil)
        #expect(!onOtherDB.entries.contains(where: { $0.key == key }), "switching DB must change the live key space")

        let switchBackError = await vm.selectKeyValueDatabase(3)
        #expect(switchBackError == nil)
        let backOnOriginalDB = try await vm.scanKeys(pattern: "\(key.display)*", cursor: nil)
        #expect(backOnOriginalDB.entries.contains(where: { $0.key == key }))

        let deleteError = await vm.writeKeyValue(.delete(key: key), presenter: nil)
        #expect(deleteError == nil)
        vm.disconnect()
    }

    /// Chooses another database while a write waits for its answer, and then
    /// approves the write.
    private struct SwitchingPrompter: WritePrompter {
        let choose: @MainActor @Sendable () async -> Void

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            await choose()
            return .approved(typed: prompt.expectedTypedName)
        }
    }

    /// The write was meant for the key shown, which the other database can
    /// hold under the same name.
    @Test func aWriteDoesNotFollowToAnotherDatabase() async throws {
        guard #available(macOS 15, *) else { return }
        KeyValueRegistry.register(RedisDriver.self)

        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        await vm.connectKeyValue(profile: ConnectionProfile(
            driverID: "redis", name: "test-redis-switch-production", envColor: "production",
            host: server.host, port: server.port, tlsMode: TLSMode.disable.rawValue
        ))
        #expect(vm.errorMessage == nil)
        let key: KeyValueBytes = "berry_ui_switch_\(UUID().uuidString.prefix(8))"
        for database in [3, 4] {
            #expect(await vm.selectKeyValueDatabase(database) == nil)
            #expect(await vm.writeKeyValue(.create(key: key, value: "kept", ttl: 300), presenter: GateTestPrompter(.approve)) == nil)
        }
        #expect(await vm.selectKeyValueDatabase(3) == nil)

        let switching = SwitchingPrompter { _ = await vm.selectKeyValueDatabase(4) }
        #expect(await vm.writeKeyValue(.delete(key: key), presenter: switching) != nil)
        for database in [4, 3] {
            #expect(await vm.selectKeyValueDatabase(database) == nil)
            #expect(try await vm.keyValuePage(key).value == .string("kept"))
            let prompter = GateTestPrompter(.approve)
            #expect(await vm.writeKeyValue(.delete(key: key), presenter: prompter) == nil)
            #expect(prompter.prompts.first?.operations.first?.display.hasPrefix("DB \(database)> DEL ") == true)
        }
        vm.disconnect()
    }

    private func run(_ line: String, in console: KeyConsoleModel) async {
        console.input = line
        console.run()
        await console.waitUntilDone()
    }

    /// After each way a transaction ends, the server is asked which database
    /// the connection of the console is on.
    @Test func theConsoleIsWhereItSays() async throws {
        guard #available(macOS 15, *) else { return }
        KeyValueRegistry.register(RedisDriver.self)
        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        await vm.connectKeyValue(profile: ConnectionProfile(
            driverID: "redis", name: "test-redis-console", host: server.host, port: server.port, tlsMode: TLSMode.disable.rawValue
        ))
        #expect(vm.errorMessage == nil)
        let console = try #require(vm.keyWorkspace?.console)
        let endings: [(lines: [String], database: Int)] = [
            (["SELECT 2", "MULTI", "SET a", "EXEC", "SELECT 3"], 3),
            (["MULTI", "SELECT 5", "DISCARD"], 3),
            (["MULTI", "SELECT 5", "SELECT 9999", "EXEC"], 5),
            // The console lets a read through behind SELECT, and the server
            // refuses this one for its missing key, so EXEC does nothing.
            (["MULTI", "SELECT 6", "GET", "EXEC"], 5),
        ]
        for ending in endings {
            for line in ending.lines { await run(line, in: console) }
            #expect(console.state.prompt == "DB \(ending.database)>", "\(ending.lines)")
            await run("CLIENT INFO", in: console)
            let info = console.entries.last?.reply.text ?? ""
            #expect(info.contains(" db=\(ending.database) "), "\(info)")
            // `x` stands for an open transaction. The number behind `multi=`
            // is -1 without one before Valkey 9 and 0 since.
            #expect(info.contains(" flags=N "), "\(info)")
        }
        vm.disconnect()
    }

    @Test func connectingToRedisTearsDownAnExistingSQLSession() async throws {
        guard #available(macOS 15, *) else { return }
        KeyValueRegistry.register(RedisDriver.self)
        DriverRegistry.register(SQLiteDriver.self)

        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let sqliteFilePath = tempStorePath()
        FileManager.default.createFile(atPath: sqliteFilePath, contents: nil)
        await vm.openSQLiteFile(at: URL(fileURLWithPath: sqliteFilePath))
        #expect(vm.errorMessage == nil, "precondition: SQLite file open must succeed")
        #expect(vm.session != nil, "precondition: a SQL session must be active before connecting to Redis")

        let profile = ConnectionProfile(
            driverID: "redis", name: "test-redis-xor",
            host: server.host, port: server.port,
            tlsMode: TLSMode.disable.rawValue
        )
        await vm.connectKeyValue(profile: profile)
        #expect(vm.errorMessage == nil)
 #expect(vm.session == nil, "SQL XOR NoSQL XOR key-value")
        #expect(vm.keyValueSession != nil)
    }
}
