import BerryCore
import BerryDriverKit

/// The Users tab of a SQL connection.
extension WorkspaceViewModel {
    /// Nil without a connection to a SQL server.
    var usersSource: DatabaseUsersSource? {
        guard let session = session?.requiring(database: listedDatabase) else { return nil }
        let directory = AccountDirectory(connections: accountConnections)
        return DatabaseUsersSource(
            place: DatabaseUsersSource.Place(sessionID: session.id, database: session.requiredDatabase),
            accounts: { try await directory.accounts(on: session) },
            access: { try await directory.access(of: $0, in: $1, on: session) },
            tableAccess: { try await directory.access(to: $0, in: $1, on: session) }
        )
    }

    /// What can be chosen to see who reaches it.
    var tablesWithPrivileges: [TableRef] {
        objects.filter { $0.kind == .table || $0.kind == .view }.map(\.ref)
    }
}
