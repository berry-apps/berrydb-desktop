import BerryDriverKit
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

/// The connections a plan router opens for one session: `side`, or none when
/// it is nil, as on a server that lets the user connect once.
struct SidePlanConnections {
    let router: PlanRouter
    private let name: String

    init(name: String, side: (any DriverConnection)?) {
        self.name = name
        SidePlanDriver.script.expect(side, for: name)
        router = PlanRouter(
            readOnly: ReadOnlyConnections(purpose: .plan, driverType: { _ in SidePlanDriver.self }, clock: .unhurried),
            plain: PlanConnections(driverType: { _ in SidePlanDriver.self })
        )
    }

    /// How often a connection was asked for.
    var connects: Int { SidePlanDriver.script.connects(for: name) }
}

/// Built with no arguments, so it finds its connection by the
/// configuration's name.
private struct SidePlanDriver: DatabaseDriver {
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var connections: [String: any DriverConnection] = [:]
        private var asked: [String: Int] = [:]

        func expect(_ connection: (any DriverConnection)?, for name: String) {
            lock.withLock { connections[name] = connection }
        }

        func connects(for name: String) -> Int { lock.withLock { asked[name] ?? 0 } }

        func connect(_ name: String) -> (any DriverConnection)? {
            lock.withLock {
                asked[name, default: 0] += 1
                return connections[name]
            }
        }
    }

    static let script = Script()
    static let id = DriverID.postgres
    static let displayName = "Recorded"
    static let capabilities = Capabilities(explain: true)
    static let dialect: any SQLDialect = TestSQLDialect()

    init() {}

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let connection = Self.script.connect(config.name) else {
            throw DriverError.connectionFailed("no connection scripted")
        }
        return connection
    }
}
