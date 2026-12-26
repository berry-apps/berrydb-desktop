import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import BerryKeyValueKit
import BerryTunnel
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// A key-value store that remembers the database it is in.
private actor NumberedStore: KeyValueConnection {
    nonisolated let id = UUID()
    private(set) var database: Int?
    private(set) var isClosed = false
    /// Whether a write was still held when the connection closed.
    private(set) var hasCutOffAWrite = false
    private(set) var writes = 0
    private var isWriting = false
    private let refusesDatabases: Bool
    private let held: HeldStatement?

    init(refusesDatabases: Bool = false, held: HeldStatement? = nil) {
        self.refusesDatabases = refusesDatabases
        self.held = held
    }

    func selectDatabase(_ index: Int) async throws {
        if refusesDatabases { throw DriverError.queryFailed(message: "DB index is out of range", code: nil) }
        database = index
    }

    func scan(pattern: String, cursor: String?) async throws -> KeyValueScanPage { KeyValueScanPage(entries: [], nextCursor: nil) }
    func page(_ key: KeyValueBytes, after next: String?) async throws -> KeyValuePage { KeyValuePage(value: .string("")) }
    func ttl(_ key: KeyValueBytes) async throws -> TimeInterval? { nil }
    func memoryUsage(of keys: [KeyValueBytes]) async throws -> [Int?] { keys.map { _ in nil } }
    func openChannel(database: Int, timeLimit: Duration?) async throws -> any KeyValueChannel {
        throw KeyValueConnectionError.lost
    }
    func write(_ change: KeyValueChangeSet) async throws {
        writes += 1
        isWriting = true
        await held?.hold("")
        isWriting = false
    }
    nonisolated func cancelCurrentQuery() {}
    func ping() async -> Bool { true }
    func close() async {
        hasCutOffAWrite = isWriting
        isClosed = true
    }
}

@Suite("Reopenable connection")
struct ReopenableConnectionTests {
    private struct Reset: Error {}

    private func makeConnection() -> ReopenableConnection<String> {
        ReopenableConnection("first", tunnel: nil) { "second" }
    }

    private func reopen(_ connection: ReopenableConnection<String>) async throws {
        try await connection.reopen(close: { _ in })
    }

    @Test func nothingIsSentUntilTheNewConnectionIsThere() async throws {
        let connection = makeConnection()
        connection.suspend()
        let error = await #expect(throws: DriverError.self) {
            try await connection.sending(isWrite: true) { _ in Issue.record("the request was sent") }
        }
        #expect(error?.localizedDescription == DriverError.notSent(.connectionDown).localizedDescription)
        try await reopen(connection)
        #expect(try await connection.sending(isWrite: true) { $0 } == "second")
    }

    /// Also when the error arrives only after the new connection is there.
    @Test(arguments: [true, false])
    func aRequestCutOffByALossSaysSo(isWrite: Bool) async throws {
        let connection = makeConnection()
        let error = await #expect(throws: DriverError.self) {
            try await connection.sending(isWrite: isWrite) { _ in
                connection.suspend()
                try await reopen(connection)
                throw Reset()
            }
        }
        #expect(error?.isWriteOutcomeUnknown == isWrite)
    }

    /// The driver can hear of the end while the tunnel still counts as up,
    /// most likely with the system ssh, whose exit is noticed late.
    @Test func aLossTheDriverReportsFirstSaysSo() async throws {
        let server = try await LoopbackSSHServer.start()
        let knownHosts = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: knownHosts) }
        let tunnel = try await SSHTunnel.open(
            SSHConfig(
                host: "127.0.0.1", port: server.port, username: LoopbackSSHServer.username,
                password: LoopbackSSHServer.password, acceptsNewHostKeys: true),
            targetHost: "db.test", targetPort: 6379, knownHosts: KnownHostsStore(fileURL: knownHosts))
        let connection = ReopenableConnection("first", tunnel: tunnel) { "second" }
        let losses: [any Error] = [
            DriverError.connectionLost("reset"), DataSourceError.connectionLost("reset"),
            KeyValueConnectionError.lost,
        ]
        for lost in losses {
            for isWrite in [true, false] {
                let error = await #expect(throws: DriverError.self) {
                    try await connection.sending(isWrite: isWrite) { _ in throw lost }
                }
                #expect(error?.isWriteOutcomeUnknown == isWrite)
            }
        }
        await #expect(throws: Reset.self) { try await connection.sending(isWrite: true) { _ in throw Reset() } }
        #expect(tunnel.isConnected)
        await tunnel.close()
        await server.close()
    }

    @Test func anErrorOfTheServerStaysAsItIs() async throws {
        let connection = makeConnection()
        await #expect(throws: Reset.self) { try await connection.sending(isWrite: true) { _ in throw Reset() } }
    }

    /// An approval given before the loss does not take a write past it.
    @Test func noApprovedWriteIsSentWhileThereIsNoConnection() async throws {
        let store = GateTestDataSourceConnection()
        let documents = GateTestSessions.dataSource(store)
        let insert = DataSourceChangeSet.insert(collection: "c", document: .object([("name", .string("ann"))]))
        let insertApproval = try #require(await DataSourceWriteGate.authorize([insert], on: documents, presenter: nil))
        documents.live.suspend()
        await #expect(throws: DriverError.self) {
            _ = try await DataSourceWriteGate.write(insert, on: documents, authorization: insertApproval)
        }
        insertApproval.finish()
        #expect(await store.writes.isEmpty)

        let cache = GateTestKeyValueConnection()
        let keys = GateTestSessions.keyValue(cache)
        let create = KeyValueChangeSet.create(key: "k", value: "v", ttl: nil)
        let createApproval = try #require(await KeyValueWriteGate.authorize([create], on: keys, presenter: nil))
        keys.live.suspend()
        await #expect(throws: DriverError.self) {
            try await KeyValueWriteGate.write(create, on: keys, authorization: createApproval)
        }
        createApproval.finish()
        #expect(await cache.writes.isEmpty)
    }

    /// Its answer would be lost, and what is still in a buffer here as well.
    @Test func aClosingSessionWaitsForTheWriteThatWasSent() async throws {
        let held = HeldStatement()
        let store = NumberedStore(held: held)
        let session = makeSession(store, then: NumberedStore())
        let writing = Task {
            try await session.live.sending(isWrite: true) {
                try await $0.write(KeyValueChangeSet.create(key: "k", value: "v", ttl: nil))
            }
        }
        try await until { await store.writes == 1 }
        let closing = Task { await session.closeWhenIdle() }
        // Gives a close that does not wait the time to happen. A busy
        // machine can only hide the mistake, not fail the test.
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(await store.isClosed == false)
        held.release()
        try await writing.value
        try await within { await closing.value }
        #expect(await store.isClosed)
        #expect(await store.hasCutOffAWrite == false)
    }

    /// Nothing answers a write whose SSH connection is gone, so the close
    /// does not wait for it.
    @Test func aClosingSessionDoesNotWaitForALostConnection() async throws {
        let server = try await LoopbackSSHServer.start()
        let knownHosts = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: knownHosts) }
        let tunnel = try await SSHTunnel.open(
            SSHConfig(
                host: "127.0.0.1", port: server.port, username: LoopbackSSHServer.username,
                password: LoopbackSSHServer.password, acceptsNewHostKeys: true),
            targetHost: "db.test", targetPort: 6379, knownHosts: KnownHostsStore(fileURL: knownHosts))
        let held = HeldStatement()
        let store = NumberedStore(held: held)
        let connection = ReopenableConnection<NumberedStore>(store, tunnel: tunnel, connect: nil)
        let writing = Task {
            try await connection.sending(isWrite: true) {
                try await $0.write(KeyValueChangeSet.create(key: "k", value: "v", ttl: nil))
            }
        }
        try await until { await store.writes == 1 }
        await server.close()
        try await until { !tunnel.isConnected }
        try await within { await connection.waitForWrites() }
        held.release()
        _ = await writing.result
        await tunnel.close()
    }

    private func makeSession(_ first: NumberedStore, then second: NumberedStore) -> KeyValueSession {
        KeyValueSession(
            profileID: nil, isProduction: false, connection: first,
            capabilities: KeyValueCapabilities(write: true, ttl: true), driverDisplayName: "Redis",
            displayName: "cache", database: 1, connect: { second })
    }

    @Test func aKeyValueSessionGoesBackToTheChosenDatabase() async throws {
        let (first, second) = (NumberedStore(), NumberedStore())
        let session = makeSession(first, then: second)
        let copy = session
        try await session.selectDatabase(7)
        session.live.suspend()
        try await session.reopen()
        #expect(await second.database == 7)
        #expect(copy.connection.id == second.id)
        try await until { await first.isClosed }
    }

    /// The same key can stand for something else in another database.
    @Test func withoutTheChosenDatabaseTheSessionStaysClosed() async throws {
        let (first, second) = (NumberedStore(), NumberedStore(refusesDatabases: true))
        let session = makeSession(first, then: second)
        try await session.selectDatabase(7)
        session.live.suspend()
        await #expect(throws: DriverError.self) { try await session.reopen() }
        #expect(await second.isClosed)
        await #expect(throws: DriverError.self) { _ = try await session.live.sending(isWrite: false) { try await $0.get("k") } }
    }
}
