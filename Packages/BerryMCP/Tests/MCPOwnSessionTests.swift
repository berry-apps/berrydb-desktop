import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryMCP
import Foundation
import Testing

/// The SQL factory registers the connection it opens. Inside the app that
/// is the relay's connection, which a workspace on the same saved profile
/// then lists as the app's own session.
@Suite("MCP own session")
struct MCPOwnSessionTests {
    @Test func aSQLSessionIsRegisteredUnderItsProfile() async throws {
        let factories = MCPConnectionFactories(registries: MCPDriverRegistries(sql: { _ in RelayDriver.self }))
        let profile = MCPConnectionProfile(id: UUID(), driverID: .postgres, config: .sqlite(path: ":memory:"))

        let session = try await factories.sql(profile)

        // No app session: the relay opens by profile.
        #expect(
            await OwnServerSessions.shared.roles(sessionID: UUID(), profileID: profile.id)
                == [RelayConnection.sessionID: .mcpRelay]
        )
        #expect(await OwnServerSessions.shared.roles(sessionID: UUID(), profileID: UUID()).isEmpty)
        try await session.lifecycle.close()
    }
}

private struct RelayDriver: DatabaseDriver {
    static let id = DriverID.postgres
    static let displayName = "Relay"
    static let capabilities = Capabilities()
    static let dialect: any SQLDialect = SQLiteDialect()
    init() {}

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection { RelayConnection() }
}

private actor RelayConnection: ReadOnlyExecuting, ServerSessionIdentifying {
    static let sessionID = ServerSessionID(3131)

    nonisolated let id = UUID()
    nonisolated var serverSessionID: ServerSessionID? { Self.sessionID }

    func prepareReadOnly() async throws {}
    nonisolated func executeReadOnly(_ sql: String, timeout: Duration) -> AsyncThrowingStream<ResultEvent, Error> {
        .init { $0.finish() }
    }

    nonisolated func executeReadOnly(
        _ sql: String, parameters: [SQLParameter], timeout: Duration
    ) -> AsyncThrowingStream<ResultEvent, Error> { .init { $0.finish() } }
    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> { .init { $0.finish() } }
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) async throws {}
    nonisolated var introspector: any Introspector { fatalError("the relay's session reads no catalog here") }
    func ping() async -> Bool { true }
    func close() async {}
}
