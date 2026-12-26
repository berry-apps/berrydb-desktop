import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation

@testable import BerryCore

/// A PostgreSQL session on `main` whose plans are made on `side`, without a
/// driver in the process-wide registry.
struct SplitPlans {
    static let driverType: @Sendable (DriverID) -> (any DatabaseDriver.Type)? = { _ in SidePlanDriver.self }

    let session: Session
    let router: PlanRouter

    init(main: any DriverConnection, side: RecordedConnection, isProduction: Bool = false) {
        let name = UUID().uuidString
        SidePlanDriver.connections.withLock { $0[name] = side }
        session = Session(
            id: UUID(), profileID: nil, isProduction: isProduction,
            config: ConnectionConfig(driver: .postgres, name: name, database: "shop"),
            connection: main, capabilities: Capabilities(transactions: true, explain: true),
            dialect: PostgresDialect(), driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        router = PlanRouter(
            readOnly: ReadOnlyConnections(purpose: .plan, driverType: { _ in SidePlanDriver.self }, clock: .system),
            plain: PlanConnections(driverType: { _ in SidePlanDriver.self })
        )
    }
}

/// Built with no arguments, so it finds its connection by the
/// configuration's name.
private struct SidePlanDriver: DatabaseDriver {
    final class Connections: @unchecked Sendable {
        private let lock = NSLock()
        private var byName: [String: RecordedConnection] = [:]

        func withLock<Value>(_ body: (inout [String: RecordedConnection]) -> Value) -> Value {
            lock.withLock { body(&byName) }
        }
    }

    static let connections = Connections()
    static let id = DriverID.postgres
    static let displayName = "Recorded"
    static let capabilities = Capabilities(explain: true)
    static let dialect: any SQLDialect = PostgresDialect()

    init() {}

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let connection = Self.connections.withLock({ $0[config.name] }) else {
            throw DriverError.connectionFailed("no connection scripted")
        }
        return connection
    }
}
