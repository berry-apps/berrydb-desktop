import BerryDriverKit
import BerryStore
import Foundation

/// The value of a window that shows another database of a saved connection.
/// macOS keeps it to restore the window, so it names the connection and holds
/// no secret.
public struct DatabaseWorkspaceTarget: Codable, Hashable, Sendable {
    public let profileID: UUID
    public let database: String
    private let windowID: UUID

    public init(profileID: UUID, database: String) {
        self.profileID = profileID
        self.database = database
        self.windowID = UUID()
    }

    @MainActor private static var pendingOpens: Set<UUID> = []

    /// The scene value survives restoration. An explicit open request only
    /// exists in the process that received the selection.
    @MainActor func authorizeInitialConnection() {
        Self.pendingOpens.insert(windowID)
    }

    @MainActor func consumeInitialConnectionAuthorization() -> Bool {
        Self.pendingOpens.remove(windowID) != nil
    }
}

extension DriverID {
    /// Whether a server of this kind holds several databases.
    var hasDatabases: Bool { [.postgres, .mysql, .sqlserver, .mongodb].contains(self) }
}

extension ConnectionProfile {
    /// Whether the server holds databases that a window can be opened for.
    var hasDatabases: Bool { driver?.hasDatabases == true }

    /// The database the connection opens by itself. Nil where it opens none,
    /// as MySQL without a name, or where only the server knows it, as the
    /// default database of a login on SQL Server.
    var ownDatabase: String? {
        if let database, !database.isEmpty { return database }
        return switch driver {
        // The server takes the user's name for it
        // (https://www.postgresql.org/docs/current/protocol-message-formats.html).
        case .postgres: username ?? "postgres"
        case .mongodb: "test"
        default: nil
        }
    }

    /// The connection with `database` in place of its own one. On MongoDB the
    /// account stays that of the saved connection: without a name for it, the
    /// server looks it up in the database that the connection opens.
    func opening(_ database: String?) -> ConnectionProfile {
        guard let database else { return self }
        var changed = self
        changed.database = database
        if driver == .mongodb, changed.mongoAuthDatabase?.isEmpty != false {
            changed.mongoAuthDatabase = self.database.flatMap { $0.isEmpty ? nil : $0 } ?? "admin"
        }
        return changed
    }
}
