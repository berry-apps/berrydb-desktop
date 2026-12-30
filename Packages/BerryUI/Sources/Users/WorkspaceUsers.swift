import BerryCore
import BerryDriverKit

/// The Users tab of a SQL connection.
extension WorkspaceViewModel {
    /// Nil without a connection to a SQL server.
    var usersSource: DatabaseUsersSource? {
        guard let own = session else { return nil }
        let session = own.requiring(database: listedDatabase)
        let directory = AccountDirectory(connections: accountConnections)
        var logins: (@Sendable (AccountListing) -> LoginDatabasesSource)?
        if let dialect = own.dialect as? any LoginMapping {
            logins = { LoginDatabasesSource(dialect, $0, directory, on: own) }
        }
        return DatabaseUsersSource(
            place: DatabaseUsersSource.Place(sessionID: session.id, database: session.requiredDatabase),
            accounts: { try await directory.accounts(on: session) },
            access: { try await directory.access(of: $0, in: $1, on: session) },
            tableAccess: { try await directory.access(to: $0, in: $1, on: session) },
            logins: logins, review: accessReviewSource(on: session)
        )
    }

    /// Nil for an engine whose accounts cannot be reviewed.
    ///
    /// A review takes up to two minutes. On a connection of its own it keeps
    /// nobody from looking at one account meanwhile, and none is left open
    /// after it.
    private func accessReviewSource(on session: Session) -> AccessReviewSource? {
        guard session.dialect is any AccessReviewing else { return nil }
        let open = openReviewConnections
        return AccessReviewSource(
            name: session.displayName, isProduction: { [weak self] in self?.isSchemaReadOff ?? true }, isOfWholeServer: session.config.driver == .mysql,
            dialect: session.dialect as? any AccessRevoking,
            review: { database in
                let connections = open()
                defer { Task { await connections.closeAll() } }
                return try await AccountDirectory(connections: connections).review(on: session.requiring(database: database))
            }
        )
    }

    /// What can be chosen to see who reaches it.
    var tablesWithPrivileges: [TableRef] {
        objects.filter { $0.kind == .table || $0.kind == .view }.map(\.ref)
    }
}
