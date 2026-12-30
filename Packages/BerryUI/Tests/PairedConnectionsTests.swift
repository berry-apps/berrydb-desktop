import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryStore
import Foundation
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryTunnel
@testable import BerryUI

/// Two servers read at once, each on a session of its own.
@MainActor
@Suite("Reading from two connections at once")
struct PairedConnectionsTests {
    private let pairs = PairedConnections(manager: ConnectionManager(driverType: { _ in PairDriver.self }))
    private let one = RecordedConnection(matching: .contains), other = RecordedConnection(matching: .contains)

    @Test func aSideThatIsNotOpenedLeavesTheAnswerOfTheOther() async throws {
        let begun = Date()
        let one = self.one
        let source = PairDriver.side { one }
        let target = PairDriver.side { throw DriverError.connectionFailed("no route to secret-host") }
        let answers = try await pairs.answers(of: [.source: source, .target: target]) { session in
            #expect(!session.recordHistory)
            for try await _ in session.connection.execute("SELECT 1") {}
            return session.config.name
        }
        let read = try #require(answers[.source]), failed = try #require(answers[.target])
        #expect(read.value == source.config.name && read.failure == nil && read.readAt >= begun)
        #expect(failed.value == nil && failed.failure == PairText.notOpened(DriverError.notConnected))
        #expect(one.statements == ["SELECT 1"])
        try await waitUntil { one.isClosed }
        // The work had ended, so there was no statement to stop.
        #expect(one.isClosed && one.cancelRequests == 0)
    }

    @Test func bothSidesSayWhyTheyFailed() async throws {
        let one = self.one
        let sides = [
            SchemaComparison.Side.source: PairDriver.side { one },
            .target: PairDriver.side { throw DriverError.connectionFailed("no route to secret-host") },
        ]
        let answers = try await pairs.answers(of: sides) { _ -> Int in
            var fields = ServerErrorFields()
            fields.isRefusal = true
            throw DriverError.queryFailed(message: "permission denied for secret-host", code: nil, fields: fields)
        }
        #expect(answers[.source]?.failure == RoutineWords.reason(.missingRight(nil)))
        #expect(answers[.target]?.failure == PairText.notOpened(DriverError.notConnected))
        #expect(answers.values.filter { $0.value != nil }.isEmpty)
        try await waitUntil { one.isClosed }
        #expect(one.isClosed && one.cancelRequests == 1)
    }

    @Test func whatTheServerSaysIsNotRepeated() {
        var stopped = ServerErrorFields()
        stopped.isStop = true
        let late = L("The server did not answer in time.")
        let errors: [(any Error, String)] = [
            (DriverError.connectionLost("secret-host closed it"), L("The connection to the server was lost.")),
            (DriverError.connectionFailed("no route to secret-host"), PairText.notOpened(DriverError.notConnected)),
            (DriverError.queryFailed(message: "secret-host", code: 1146), RoutineWords.reason(.failed(code: "1146"))),
            (DriverError.queryFailed(message: "secret-host", code: nil, fields: stopped), late),
            // The driver of PostgreSQL reports its limit in time so.
            (DriverError.cancelled, late), (SideReadTimedOut(), late),
            (DriverError.unsupported("secret-host"), RoutineWords.reason(.failed(code: nil))),
            (CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "secret-host"]), RoutineWords.reason(.failed(code: nil))),
        ]
        for (error, words) in errors {
            #expect(PairText.notRead(error, driver: .postgres) == words && !words.contains("secret-host"))
        }
        // The missing right is told, and not the account with its host.
        let refused = PairText.notRead(AccessReadRefused(reader: "app@secret-host", privilege: "SELECT ON mysql.*"), driver: .mysql)
        #expect(refused.contains("SELECT ON mysql.*") && !refused.contains("app@") && !refused.contains("secret-host"))
        let asked = SSHSecretNeeded(kind: .password, wasWrong: false, server: "ops@secret-host:22", message: "SSH: missing password for secret-host")
        let hint = PairText.notOpened(asked)
        #expect(hint == L("Open this connection in a window and keep it open, then compare again.") && !hint.contains("secret-host"))
    }

    @Test func aCancelClosesBothSessions() async throws {
        let (one, other, pairs) = (self.one, self.other, self.pairs)
        let source = PairDriver.side { one }, target = PairDriver.side { other }
        let gates = [source.config.name: HoldGate(), target.config.name: HoldGate()]
        let reading = Task {
            try await pairs.answers(of: [.source: source, .target: target]) { session in
                guard let gate = gates[session.config.name] else { return 1 }
                // A driver that does not end its statement with the task.
                await Task { await gate.hold() }.value
                return 0
            }
        }
        for gate in gates.values { await gate.waitUntilHeld() }
        reading.cancel()
        await #expect(throws: CancellationError.self) { try await within { try await reading.value } }
        try await waitUntil { one.isClosed && other.isClosed }
        #expect(one.isClosed && other.isClosed && one.cancelRequests == 1 && other.cancelRequests == 1)
        for gate in gates.values { await gate.release() }
    }

    @Test func theFirstFailureEndsAComparisonWithoutTheOtherServer() async throws {
        let (other, opening) = (self.other, HoldGate())
        let source = PairDriver.side {
            await opening.waitUntilHeld()
            throw DriverError.connectionFailed("no route")
        }
        let target = PairDriver.side {
            await Task { await opening.hold() }.value
            return other
        }
        let reader = SchemaSidesReader(manager: pairs.manager)
        do {
            _ = try await within { try await reader.read(source: source.compared, target: target.compared, report: { _, _ in }) }
            Issue.record("a side that was not opened was read")
        } catch let failure as SchemaSidesReader.SideFailure {
            #expect(failure.side == .source)
        }
        #expect(!other.isClosed)
        await opening.release()
        try await waitUntil { other.isClosed }
        #expect(other.isClosed)
    }

    @Test func mySQLAndMariaDBAreToldApartBeforeTheirSchemasAreRead() async throws {
        func server(_ version: String) -> RecordedConnection {
            RecordedConnection(matching: .contains, replies: [.rows("VERSION()", columns: ["VERSION()"], rows: [[.text(version)]])])
        }
        let one = server("8.4.3"), other = server("11.4.2-MariaDB")
        // Their catalogs refuse to be read, which would fail with a side.
        let source = PairDriver.side(.mysql) { WrappedConnection(one) }, target = PairDriver.side(.mysql) { WrappedConnection(other) }
        let reader = SchemaSidesReader(manager: pairs.manager)
        await #expect(throws: SchemaComparison.Failure.differentEngines(.mysql, .mariadb)) {
            try await reader.read(source: source.compared, target: target.compared, report: { _, _ in })
        }
        try await waitUntil { one.isClosed && other.isClosed }
        #expect(one.isClosed && other.isClosed)
    }

    @Test func aSessionThatOpensAfterTheCancelIsClosedAtOnce() async throws {
        let (one, pairs, opening) = (self.one, self.pairs, HoldGate())
        // A driver that does not end its attempt with the task.
        let source = PairDriver.side {
            await Task { await opening.hold() }.value
            return one
        }
        let reading = Task { try await pairs.answers(of: [.source: source]) { _ in 0 } }
        await opening.waitUntilHeld()
        reading.cancel()
        await #expect(throws: CancellationError.self) { try await within { try await reading.value } }
        #expect(!one.isClosed)
        await opening.release()
        try await waitUntil { one.isClosed }
        #expect(one.isClosed && one.statements.isEmpty)
        #expect(await pairs.manager.openSessionCount == 0)
    }

    @Test func theFilesStayOpenUntilTheSessionIsClosed() async throws {
        let (lent, closing) = (LentToken(), HoldGate())
        func side() -> PairedConnections.Connection {
            var side = PairDriver.side { WrappedConnection(RecordedConnection(), closing: closing) }
            let token = AccessToken(url: FileManager.default.temporaryDirectory, started: false)
            lent.token = token
            side.tokens = [token]
            return side
        }
        _ = try await pairs.answers(of: [.source: side()]) { _ in 0 }
        await closing.waitUntilHeld()
        #expect(lent.token != nil)
        await closing.release()
        try await waitUntil { lent.token == nil }
        #expect(lent.token == nil)
    }

    @Test func savedConnectionsAreReadAndOneThatCannotBePreparedSaysWhy() async throws {
        let file = try ComparedShops.makeFile(), gone = try ComparedShops.makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        let keychain = AskedKeychain()
        workspace.secretReader = { _, profile in keychain.read(profile) }
        // Its own, since suites that run beside this one open sessions in the shared one.
        workspace.connectionManager = ConnectionManager()
        let shop = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path)
        var moved = ConnectionProfile(driverID: "sqlite", name: "Moved", filePath: gone.path)
        moved.fileBookmark = try FileBookmark.make(for: gone)
        try FileManager.default.removeItem(at: gone)
        let work: @Sendable (Session) async throws -> String = { session in
            for try await _ in session.connection.execute("SELECT 1") {}
            return session.config.name
        }

        let answers = try await workspace.readPair([.source: moved, .target: shop], work)
        // It can ask the person, so never for both at once.
        #expect(keychain.profiles == [moved.id, shop.id] && !keychain.wasAskedTwiceAtOnce)
        #expect(answers[.target]?.value == "Shop" && answers[.target]?.failure == nil)
        let path = gone.path
        #expect(answers[.source]?.value == nil)
        #expect(answers[.source]?.failure
            == L("BerryDB needs permission to open \(path). Open this connection once and choose the file again."))

        let again = try await workspace.readPair([.target: shop], work)
        #expect(again.count == 1 && again[.target]?.value == "Shop")
        let manager = workspace.connectionManager
        try await until { await manager.openSessionCount == 0 }
    }
}

/// Finds what a side connects to by the name of its configuration, since a
/// driver has no arguments.
private struct PairDriver: DatabaseDriver {
    typealias Server = @Sendable () async throws -> any DriverConnection

    static let id = DriverID.postgres
    static let displayName = "Pair"
    static let capabilities = Capabilities()
    static let dialect: any SQLDialect = TestSQLDialect()
    private static let servers = Mutex<[String: Server]>([:])
    init() {}

    static func side(_ driver: DriverID = PairDriver.id, _ server: @escaping Server) -> PairedConnections.Connection {
        let name = UUID().uuidString
        servers.withLock { $0[name] = server }
        return .init(config: ConnectionConfig(driver: driver, name: name), profileID: nil, isProduction: false)
    }

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let server = Self.servers.withLock({ $0[config.name] }) else { throw DriverError.notConnected }
        return try await server()
    }
}

/// Written before the reading starts, and then only read.
private final class LentToken: @unchecked Sendable {
    weak var token: AccessToken?
}

/// Notes whose secrets are read, and whether two reads met.
private final class AskedKeychain: Sendable {
    private let state = Mutex<(profiles: [UUID], isBusy: Bool, met: Bool)>(([], false, false))

    /// Each profile once as long as its reads follow each other.
    var profiles: [UUID] { state.withLock { $0.profiles } }
    var wasAskedTwiceAtOnce: Bool { state.withLock { $0.met } }

    func read(_ profile: UUID) -> String? {
        state.withLock { state in
            state.met = state.met || state.isBusy
            state.isBusy = true
            if state.profiles.last != profile { state.profiles.append(profile) }
        }
        usleep(2000)
        state.withLock { $0.isBusy = false }
        return nil
    }
}

private extension PairedConnections.Connection {
    /// The same side of a comparison of schemas.
    var compared: SchemaSidesReader.Side { .init(config: config, profileID: profileID, isProduction: isProduction, schemas: nil) }
}

/// A scripted connection with a catalog of rules that refuses every read, and
/// whose close takes until the test lets it end.
private actor WrappedConnection: DriverConnection {
    nonisolated let id = UUID()
    private nonisolated let base: RecordedConnection
    private let closing: HoldGate?

    init(_ base: RecordedConnection, closing: HoldGate? = nil) {
        self.base = base
        self.closing = closing
    }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> { base.execute(sql) }
    nonisolated func cancelCurrentQuery() { base.cancelCurrentQuery() }
    func setDatabase(_ name: String) async throws { try await base.setDatabase(name) }
    nonisolated var introspector: any Introspector { RefusingCatalog() }
    func ping() async -> Bool { await base.ping() }
    func close() async {
        await closing?.hold()
        await base.close()
    }
}

private struct RefusingCatalog: TableRulesReading {
    func databases() async throws -> [DatabaseInfo] { throw DriverError.notConnected }
    func objects(in database: String?) async throws -> [SchemaObject] { throw DriverError.notConnected }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail { throw DriverError.notConnected }
    func tableStats(_ ref: TableRef) async throws -> TableStats { throw DriverError.notConnected }
    func ddl(of object: SchemaObject) async throws -> String { throw DriverError.notConnected }
    func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] { throw DriverError.notConnected }
}
