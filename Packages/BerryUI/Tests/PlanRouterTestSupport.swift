import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation

@testable import BerryCore

extension ReadOnlyClock {
    /// Real time with bounds sixty times as long: opening a scripted
    /// connection must not run out of its 15 seconds while a loaded machine
    /// keeps the test waiting between two steps.
    static let unhurried = ReadOnlyClock(
        now: { ContinuousClock.now },
        sleep: { try await Task.sleep(for: $0 * 60) }
    )
}

extension ReadOnlyConnections {
    /// The connections of the registered drivers, on the `unhurried` clock.
    static func unhurried(purpose: SideConnectionPurpose = .aiReadOnly) -> ReadOnlyConnections {
        ReadOnlyConnections(purpose: purpose, driverType: DriverRegistry.driverType, clock: .unhurried)
    }
}

extension PlanRouter {
    static func unhurried() -> PlanRouter {
        PlanRouter(readOnly: .unhurried(purpose: .plan), plain: PlanConnections())
    }
}

/// A PostgreSQL session on `main` whose plans are made on `side`, without a
/// driver in the process-wide registry.
struct SplitPlans {
    static let driverType: @Sendable (DriverID) -> (any DatabaseDriver.Type)? = { _ in SidePlanDriver.self }

    let session: Session
    let router: PlanRouter

    init(main: any DriverConnection, side: RecordedConnection, isProduction: Bool = false) {
        let name = UUID().uuidString
        session = Session(
            id: UUID(), profileID: nil, isProduction: isProduction,
            config: ConnectionConfig(driver: .postgres, name: name, database: "shop"),
            connection: main, capabilities: Capabilities(transactions: true, explain: true),
            dialect: PostgresDialect(), driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        router = Self.router(to: side, of: name)
    }

    /// - Parameter name: of the connection whose plans go to `side`.
    static func router(to side: RecordedConnection, of name: String) -> PlanRouter {
        SidePlanDriver.connections.withLock { $0[name] = side }
        return PlanRouter(
            readOnly: ReadOnlyConnections(purpose: .plan, driverType: { _ in SidePlanDriver.self }, clock: .unhurried),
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
