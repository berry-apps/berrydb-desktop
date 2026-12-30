import BerryDriverKit
import Foundation

/// What an extra connection of a session is opened for. The purpose names
/// the connection on the server, so an administrator reading the server's
/// session list can tell the app's connections apart.
public enum SideConnectionPurpose: Sendable, Hashable {
    case metadata
    case monitor
    case plan
    case diagram
    case aiReadOnly
    case reading

    /// The name of `ownRole`.
    public var applicationName: String { ownRole.applicationName }

    /// The name of a connection of this purpose that the server keeps
    /// read-only (`ReadOnlyConnections`).
    var readOnlyApplicationName: String {
        switch self {
        case .plan: "BerryDB plan (read-only)"
        case .metadata, .monitor, .diagram, .aiReadOnly, .reading: applicationName
        }
    }

    public var ownRole: OwnSessionRole {
        switch self {
        case .metadata: .metadata
        case .monitor: .monitor
        case .plan: .plan
        case .diagram: .diagram
        case .aiReadOnly: .aiReadOnly
        case .reading: .reading
        }
    }
}

extension OwnSessionRole {
    /// The name a connection of this role gives the server. Sent at connect
    /// where the driver can: `application_name` on PostgreSQL, the program
    /// name on SQL Server. On MySQL and MariaDB each statement carries it.
    package var applicationName: String {
        switch self {
        // Not in `OwnServerSessions.helperApplications`: every copy of the
        // app sends it, so it does not tell whose session one is.
        case .main: ConnectionConfig.mainApplicationName
        case .metadata: "BerryDB metadata"
        case .monitor: "BerryDB monitor"
        case .plan: "BerryDB plan"
        case .diagram: "BerryDB diagram"
        case .aiReadOnly: "BerryDB AI (read-only)"
        case .reading: "BerryDB reading"
        case .privilegeCheck: "BerryDB privilege check"
        case .backup: "BerryDB backup"
        case .mcpRelay, .mcpHelper: OwnServerSessions.mcpApplicationName
        }
    }

    /// Whether a connection of this role reads definitions of objects and
    /// runs no statement of a person or of the assistant. What those mean,
    /// and their plan, follows the settings of the session.
    var readsDefinitions: Bool {
        switch self {
        case .metadata, .diagram, .backup: true
        case .main, .plan, .aiReadOnly, .reading, .mcpRelay, .mcpHelper, .monitor, .privilegeCheck: false
        }
    }
}

/// The server sessions this process holds, so a list of a server's sessions
/// can mark them and refuse to end them.
///
/// A connection is registered once, when it opens, and its identifier is
/// read each time the registry is asked: PostgreSQL gives a connection a new
/// backend when it reconnects to switch database, and a number stored at
/// registration would then name a session that is gone, or someone else's.
/// A closed connection answers nil (`ServerSessionIdentifying`), and a
/// connection that was released drops out, so nothing has to be removed by
/// hand.
public actor OwnServerSessions {
    public static let shared = OwnServerSessions()

    /// The name the MCP relay and the `berrydb-mcp` helper give the server.
    /// The helper is another process, so its sessions are known here only by
    /// this name.
    public static let mcpApplicationName = "BerryDB MCP (read-only)"

    /// Application names that mark a session of one of the app's other
    /// processes.
    public static let helperApplications: [String: OwnSessionRole] = [mcpApplicationName: .mcpHelper]

    private struct Entry {
        weak var connection: (any ServerSessionIdentifying)?
        let role: OwnSessionRole
        let sessionID: UUID?
        let profileID: UUID?
    }

    private var entries: [Entry] = []

    public init() {}

    /// Records that `connection` serves `role`. `sessionID` is the app
    /// session the connection belongs to and `profileID` the saved profile
    /// it was opened from; a connection is found again through either.
    public func register(
        _ connection: any ServerSessionIdentifying, role: OwnSessionRole, sessionID: UUID?, profileID: UUID?
    ) {
        entries.removeAll { $0.connection == nil }
        entries.append(Entry(
            connection: connection, role: role, sessionID: sessionID, profileID: profileID
        ))
    }

    /// How many connections were registered and are not known to be gone.
    var registeredCount: Int { entries.count }

    /// The sessions this process holds on the server of the app session
    /// `sessionID`: those registered for that session, and those registered
    /// for the saved profile it was opened from, which covers the MCP relay
    /// and a second window on the same profile.
    public func roles(sessionID: UUID, profileID: UUID?) -> [ServerSessionID: OwnSessionRole] {
        var roles: [ServerSessionID: OwnSessionRole] = [:]
        for entry in entries {
            let sameSession = entry.sessionID == sessionID
            let sameProfile = profileID != nil && entry.profileID == profileID
            guard sameSession || sameProfile, let id = entry.connection?.serverSessionID else { continue }
            roles[id] = entry.role
        }
        return roles
    }
}
