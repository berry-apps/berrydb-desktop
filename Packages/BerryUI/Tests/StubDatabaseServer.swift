import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import Foundation
import Synchronization

@testable import BerryCore
@testable import BerryUI

/// A server with several databases that needs no process: each connection to
/// it is a `SwitchingConnection`. The driver finds the server by the name of
/// the connection, so tests that run at the same time keep apart.
final class StubDatabaseServer: Sendable {
    static let tables = ["shop": ["orders", "customers"], "archive": ["orders", "invoices"], "maintenance": ["jobs"]]

    private struct State {
        var databases = [
            DatabaseInfo(name: "archive"), DatabaseInfo(name: "maintenance", isSystem: true), DatabaseInfo(name: "shop"),
        ]
        var refusal: String?
        var opened: [(database: String, connection: SwitchingConnection)] = []
        var passwords: [String: String] = [:]
    }

    private static let servers = Mutex<[String: StubDatabaseServer]>([:])

    let name = "stub-\(UUID().uuidString)"
    private let state = Mutex(State())

    init() { Self.servers.withLock { $0[name] = self } }

    static func named(_ name: String) -> StubDatabaseServer? { servers.withLock { $0[name] } }

    /// The database of each connection, in the order they were opened.
    var openedDatabases: [String] { state.withLock { $0.opened.map(\.database) } }

    func databases() throws -> [DatabaseInfo] {
        let (list, refusal) = state.withLock { ($0.databases, $0.refusal) }
        if let refusal { throw DriverError.unsupported(refusal) }
        return list
    }

    /// The new password that the document connections go on with, by the
    /// database each works in.
    var passwords: [String: String] { state.withLock { $0.passwords } }

    func goOn(with password: String, in database: String) { state.withLock { $0.passwords[database] = password } }

    func refuseList(_ reason: String?) { state.withLock { $0.refusal = reason } }

    func drop(_ database: String) async {
        let connections = state.withLock { state in
            state.databases.removeAll { $0.name == database }
            return state.opened.map(\.connection)
        }
        for connection in connections { await connection.drop(database) }
    }

    func connect(to database: String) throws -> SwitchingConnection {
        let isThere = state.withLock { state in state.databases.contains { $0.name == database } }
        guard isThere else { throw DriverError.connectionFailed("database \"\(database)\" does not exist") }
        let connection = SwitchingConnection(Self.tables, current: database, databases: { [self] in try databases() })
        state.withLock { $0.opened.append((database, connection)) }
        return connection
    }

    /// A saved connection to the database `shop`.
    var profile: ConnectionProfile {
        // Nothing listens on port 1, should anything try it.
        ConnectionProfile(driverID: "postgres", name: name, host: "127.0.0.1", port: 1, username: "app", database: "shop")
    }

    /// A window of its own on the store at `path`.
    @MainActor
    func window(on path: String, sealKeys: MCPAccessKeyStore? = nil) throws -> WorkspaceViewModel {
        let window = try WorkspaceViewModel(storePath: path, sealKeys: sealKeys)
        window.intelligenceEntitled = false
        window.secretReader = { _, _ in nil }
        window.connectionManager = ConnectionManager(driverType: { _ in StubDatabaseDriver.self })
        window.metadataConnections = MetadataConnections(driverType: { _ in StubDatabaseDriver.self })
        window.dataSourceDriver = { _ in StubDocumentDriver.self }
        return window
    }
}

struct StubDatabaseDriver: DatabaseDriver {
    static let id = DriverID.postgres
    static let displayName = "Stub"
    static let capabilities = Capabilities(multipleDatabases: true)
    static let dialect: any SQLDialect = TestSQLDialect()

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let server = StubDatabaseServer.named(config.name) else { throw DriverError.notConnected }
        return try server.connect(to: config.database ?? "")
    }
}

/// The same server for a saved connection whose driver is MongoDB's. As
/// there, a database that is not listed can be opened and holds nothing.
struct StubDocumentDriver: DataSourceDriver {
    static let id = DriverID.mongodb
    static let displayName = "Stub documents"
    static let kind = DataSourceKind.document
    static let capabilities = DataSourceCapabilities(write: true)

    func connect(_ config: ConnectionConfig) async throws -> any DataSourceConnection {
        guard let server = StubDatabaseServer.named(config.name) else { throw DataSourceError.notConnected }
        return StubDocumentConnection(server: server, config: config)
    }
}

actor StubDocumentConnection: DatabaseListing {
    nonisolated let id = UUID()
    nonisolated let workingDatabase: String
    /// As `MongoConnection` has it.
    nonisolated let accountScope: DataSourceAccountScope?
    private nonisolated let server: StubDatabaseServer
    private nonisolated let username: String?

    init(server: StubDatabaseServer, config: ConnectionConfig) {
        self.server = server
        username = config.username
        let database = config.database ?? "test"
        workingDatabase = database
        let accounts = config.mongoAuthDatabase ?? database
        accountScope = accounts == database ? nil : DataSourceAccountScope(accounts: accounts, roles: database)
    }

    func databases() async throws -> [DatabaseInfo] { try server.databases() }

    func listCollections() async throws -> [CollectionRef] {
        let isListed = try server.databases().contains { $0.name == workingDatabase }
        return isListed ? (StubDatabaseServer.tables[workingDatabase] ?? []).map { CollectionRef(name: $0) } : []
    }

    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.complete(DataSourceStats(itemsReturned: 0, duration: .zero)))
            continuation.finish()
        }
    }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult { DataSourceWriteResult(affectedCount: 1) }
    func changePassword(of username: String, to password: String) async throws {}
    nonisolated func signsIn(as username: String) -> Bool { username == self.username }
    nonisolated func useFromNowOn(password: String) { server.goOn(with: password, in: workingDatabase) }
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { StubDocumentIntrospector() }
    func ping() async -> Bool { true }
    func close() async {}
}

private struct StubDocumentIntrospector: DataSourceIntrospector {
    func collections() async throws -> [CollectionRef] { [] }
    func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
}
