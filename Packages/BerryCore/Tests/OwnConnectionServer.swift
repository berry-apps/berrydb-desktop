import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation

@testable import BerryCore

/// A server for the tests of the app's own connections. It gives each
/// connection the next session id, as `ServerSessionIdentifying` asks: the
/// connection answers it while it is open and nil once it is closed.
final class OwnConnectionServer: @unchecked Sendable {
    /// Registered under the name of its configurations, because a driver is
    /// built with no arguments.
    let name = UUID().uuidString
    /// Awaited with each statement and with the read-only setup; what it
    /// throws is the server's refusal.
    private let answer: @Sendable (String) async throws -> Void
    private let lock = NSLock()
    private var opened: [ServedConnection] = []
    private var dialed: [ConnectionConfig] = []
    private var received: [String] = []

    init(answer: @escaping @Sendable (String) async throws -> Void = { _ in }) {
        self.answer = answer
        OwnConnectionServers.shared.add(self)
    }

    /// What the server knows of a connection's setup besides its statements.
    static let readOnlySetup = "read-only setup"

    static let driverType: @Sendable (DriverID) -> (any DatabaseDriver.Type)? = { _ in ServedDriver.self }

    func config(_ driver: DriverID) -> ConnectionConfig {
        ConnectionConfig(driver: driver, name: name, host: "db.example.com", username: "app", database: "shop")
    }

    /// An app session on this server whose own connection the tests of a
    /// side connection leave alone.
    func session(_ driver: DriverID, profileID: UUID? = nil) -> Session {
        Session(
            id: UUID(), profileID: profileID, isProduction: false, config: config(driver),
            connection: RecordedConnection(), capabilities: ServedDriver.capabilities, dialect: ServedDriver.dialect,
            driverDisplayName: "Served", tunnel: nil, recordHistory: false
        )
    }

    /// The configuration each connect was given, in order.
    var configs: [ConnectionConfig] { lock.withLock { dialed } }
    var statements: [String] { lock.withLock { received } }
    /// Kept, so that a connection is not missing from a registry only
    /// because nothing holds it.
    var connections: [ServedConnection] { lock.withLock { opened } }

    fileprivate func connect(_ config: ConnectionConfig) -> ServedConnection {
        lock.withLock {
            dialed.append(config)
            let connection = ServedConnection(number: Int64(opened.count + 1), server: self)
            opened.append(connection)
            return connection
        }
    }

    fileprivate func receive(_ statement: String) async throws {
        lock.withLock { received.append(statement) }
        try await answer(statement)
    }
}

private final class OwnConnectionServers: @unchecked Sendable {
    static let shared = OwnConnectionServers()
    private let lock = NSLock()
    private var servers: [String: OwnConnectionServer] = [:]

    func add(_ server: OwnConnectionServer) { lock.withLock { servers[server.name] = server } }
    func server(named name: String) -> OwnConnectionServer? { lock.withLock { servers[name] } }
}

private struct ServedDriver: DatabaseDriver {
    static let id = DriverID.postgres
    static let displayName = "Served"
    static let capabilities = Capabilities(explain: true)
    static let dialect: any SQLDialect = SQLiteDialect()
    init() {}

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let server = OwnConnectionServers.shared.server(named: config.name) else {
            throw DriverError.connectionFailed("No server has this configuration's name")
        }
        return server.connect(config)
    }
}

actor ServedConnection: ReadOnlyExecuting, ServerSessionIdentifying, WholeDefinitionReading {
    nonisolated let id = UUID()
    /// The number the server gave the connection's session.
    nonisolated let number: Int64
    private let server: OwnConnectionServer
    private nonisolated let openness = Openness()
    private(set) var readsDefinitionsWhole = false

    init(number: Int64, server: OwnConnectionServer) {
        self.number = number
        self.server = server
    }

    private final class Openness: @unchecked Sendable {
        private let lock = NSLock()
        private var closed = false
        var isClosed: Bool { lock.withLock { closed } }
        func close() { lock.withLock { closed = true } }
    }

    nonisolated var isClosed: Bool { openness.isClosed }
    nonisolated var serverSessionID: ServerSessionID? { isClosed ? nil : ServerSessionID(number) }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        let server = server
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    try await server.receive(sql)
                    continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    func readDefinitionsWhole() async { readsDefinitionsWhole = true }

    func prepareReadOnly() async throws { try await server.receive(OwnConnectionServer.readOnlySetup) }

    nonisolated func executeReadOnly(_ sql: String, timeout: Duration) -> AsyncThrowingStream<ResultEvent, Error> {
        execute(sql)
    }

    nonisolated func executeReadOnly(
        _ sql: String, parameters: [SQLParameter], timeout: Duration
    ) -> AsyncThrowingStream<ResultEvent, Error> { execute(sql) }
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) async throws { try await server.receive("USE \(name)") }
    nonisolated var introspector: any Introspector { RecordedConnection().introspector }
    func ping() async -> Bool { !isClosed }
    func close() async { openness.close() }
}
