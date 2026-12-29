import BerryDriverKit
import Foundation

/// Opens a connection of the app's own under the name the server lists it
/// by, and records in `ownSessions` which session it holds there. The main
/// connection, each pool of side connections and the MCP relay open through
/// it, so none of them can leave out one of the steps.
///
/// The connection is recorded as soon as it exists, before any statement
/// that sets it up: the server lists it from then on. A connection that
/// fails its setup is closed by the caller, and the registry forgets a
/// closed connection by itself.
///
/// One that reads definitions is set up here to be shown whole ones, so
/// that no reader has to think of it.
///
/// `name` is set on the copy of `config` the driver gets, and nowhere else.
package enum OwnConnection {
    package static func open(
        _ config: ConnectionConfig, named name: String, role: OwnSessionRole, sessionID: UUID?, profileID: UUID?,
        driver: any DatabaseDriver.Type, ownSessions: OwnServerSessions = .shared
    ) async throws -> any DriverConnection {
        let connection = try await config.withApplicationName(name).connecting {
            try await driver.init().connect($0)
        }
        if let identifying = connection as? any ServerSessionIdentifying {
            await ownSessions.register(identifying, role: role, sessionID: sessionID, profileID: profileID)
        }
        if role.readsDefinitions, let reading = connection as? any WholeDefinitionReading { await reading.readDefinitionsWhole() }
        return connection
    }
}
