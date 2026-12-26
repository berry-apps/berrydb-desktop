import BerryDriverKit

/// The accounts of a server.
public struct AccountListing: Sendable {
    public let scope: AccessScope
    public let accounts: [AccountInfo]

    public init(scope: AccessScope, accounts: [AccountInfo]) {
        self.scope = scope
        self.accounts = accounts
    }
}

/// Reads accounts and their privileges on the session's monitor connection:
/// a read that the server refuses there cannot end the transaction the user
/// has open, and none waits for the user's own statements. Every statement
/// goes through `QueryService` and none into the history.
public struct AccountDirectory: Sendable {
    private let connections: MetadataConnections

    /// `connections` is a pool opened for `SideConnectionPurpose.monitor`.
    public init(connections: MetadataConnections) {
        self.connections = connections
    }

    /// The accounts alone. What they may do is read for one at a time, since
    /// a server can have thousands of accounts and of tables.
    public func accounts(on session: Session) async throws -> AccountListing {
        try await reading(session) { dialect, server in
            let scope = try await dialect.accessScope(server, database: session.requiredDatabase)
            return AccountListing(scope: scope, accounts: try await dialect.accounts(server, scope: scope))
        }
    }

    public func access(of account: AccountInfo, in listing: AccountListing, on session: Session) async throws -> AccountAccess {
        try await reading(session) { dialect, server in
            let resolver = try await self.resolver(dialect, server, listing)
            let grants = try await dialect.grants(to: resolver.holders(for: account.name), server, scope: listing.scope)
            return resolver.access(of: account, grants: grants)
        }
    }

    public func access(to table: TableRef, in listing: AccountListing, on session: Session) async throws -> [TableAccess] {
        try await reading(session) { dialect, server in
            let resolver = try await self.resolver(dialect, server, listing)
            let grants = try await dialect.grants(on: table, server, scope: listing.scope)
            return resolver.access(to: Self.object(table, scope: listing.scope), grants: grants)
        }
    }

    /// `TableRef.database` is the schema where the engine has schemas.
    static func object(_ table: TableRef, scope: AccessScope) -> AccessObject {
        switch scope.product {
        case .mysql, .mariadb: AccessObject(.table, database: table.database, name: table.name)
        case .postgres: AccessObject(.table, database: scope.database, schema: table.database ?? "public", name: table.name)
        case .sqlServer, .azureSQLDatabase:
            AccessObject(.table, database: scope.database, schema: table.database ?? "dbo", name: table.name)
        }
    }

    private func resolver(
        _ dialect: any AccountReading, _ server: any ActivityQuerying, _ listing: AccountListing
    ) async throws -> AccessResolver {
        AccessResolver(
            scope: listing.scope, rules: dialect.accessRules, accounts: listing.accounts,
            memberships: try await dialect.memberships(server, scope: listing.scope)
        )
    }

    /// Runs `body` with the monitor connection, and gives a connection up
    /// that no longer answers, so that the next read connects again.
    func reading<Value: Sendable>(
        _ session: Session, _ body: (any AccountReading, any ActivityQuerying) async throws -> Value
    ) async throws -> Value {
        guard let dialect = session.dialect as? any AccountReading else {
            throw DriverError.unsupported("This engine does not list its accounts.")
        }
        let connection = try await connections.connection(for: session)
        do {
            return try await body(dialect, SideConnectionReader(session: session, connection: connection))
        } catch {
            if !(error is AccessReadRefused), await !connection.ping() { await connections.discard(sessionID: session.id) }
            throw error
        }
    }
}

/// Reads through a side connection of `session`.
struct SideConnectionReader: ActivityQuerying {
    let session: Session
    let connection: any DriverConnection

    func rows(_ statement: String) async throws -> ActivityRows {
        var columns: [String] = []
        var rows: [[BerryValue]] = []
        let connection = connection
        let events = QueryService.execute(
            statement, on: session, autoLimit: nil, recordHistory: false, via: { connection.execute($0) }
        )
        for try await event in events {
            switch event {
            case .columns(let metas): columns = metas.map(\.name)
            case .rows(let batch): rows += batch
            case .complete: break
            }
        }
        return ActivityRows(columns: columns, rows: rows)
    }
}
