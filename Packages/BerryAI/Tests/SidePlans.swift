import BerryDriverKit
import BerryDriverPostgres
import Foundation

@testable import BerryCore

/// Has the plans of a session made on `connection`, without a driver in the
/// process-wide registry. Nil is a server that lets the user connect once.
enum SidePlans {
    static func router(for session: Session, on connection: (any DriverConnection)?) -> PlanRouter {
        ScriptedSideDriver.connections.withLock { $0[session.config.name] = connection }
        return PlanRouter(
            readOnly: ReadOnlyConnections(purpose: .plan, driverType: { _ in ScriptedSideDriver.self }, clock: .system),
            plain: PlanConnections(driverType: { _ in ScriptedSideDriver.self })
        )
    }
}

/// Built with no arguments, so it finds its connection by the
/// configuration's name.
private struct ScriptedSideDriver: DatabaseDriver {
    final class Connections: @unchecked Sendable {
        private let lock = NSLock()
        private var byName: [String: any DriverConnection] = [:]

        func withLock<Value>(_ body: (inout [String: any DriverConnection]) -> Value) -> Value {
            lock.withLock { body(&byName) }
        }
    }

    static let connections = Connections()
    static let id = DriverID.postgres
    static let displayName = "Recorded"
    static let capabilities = Capabilities(explain: true)
    static let dialect: any SQLDialect = PostgresDialect()

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let connection = Self.connections.withLock({ $0[config.name] }) else {
            throw DriverError.connectionFailed("no connection scripted")
        }
        return connection
    }
}
