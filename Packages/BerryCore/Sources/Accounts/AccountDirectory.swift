import BerryDriverKit
import Foundation

/// The accounts of a server.
public struct AccountListing: Sendable {
    public let scope: AccessScope
    public let accounts: [AccountInfo]

    public init(scope: AccessScope, accounts: [AccountInfo]) {
        self.scope = scope
        self.accounts = accounts
    }

    /// Whether the connection signed in with `account`. Where the server's
    /// name for the reader is none of the list, every account of the same
    /// user name may be the one.
    public func isOwn(_ account: AccountInfo) -> Bool {
        if scope.isReader(account.name) { return true }
        guard !accounts.contains(where: { scope.isReader($0.name) }) else { return false }
        return account.name.name.lowercased() == scope.reader.name.lowercased()
    }
}

/// Reads accounts and their privileges on a connection of their own: a read
/// that the server refuses there cannot end the transaction the user has
/// open, and none waits for the user's own statements. Every statement goes
/// through `QueryService` and none into the history.
public struct AccountDirectory: Sendable {
    private let connections: MetadataConnections

    /// How long the server may take for one answer in all. A connection that
    /// broke without a word would keep a read waiting for good.
    var bound: Duration = .seconds(60)

    /// How long a review may take in all. It has many statements, and what is
    /// not read by then is a gap in it.
    var reviewBound: Duration = .seconds(120)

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
            return resolver.access(of: account, grants: AccessGrant.withoutGrantors(grants))
        }
    }

    public func access(to table: TableRef, in listing: AccountListing, on session: Session) async throws -> [TableAccess] {
        try await reading(session) { dialect, server in
            let resolver = try await self.resolver(dialect, server, listing)
            let grants = try await dialect.grants(on: table, server, scope: listing.scope)
            return resolver.access(to: Self.object(table, scope: listing.scope), grants: AccessGrant.withoutGrantors(grants))
        }
    }

    /// What every account holds, and what of it reaches further than it seems.
    /// Throws only when the accounts themselves cannot be read, or when the
    /// connection is lost.
    public func review(on session: Session) async throws -> AccessReview {
        let driver = session.config.driver
        let (listing, memberships, held, rules) = try await reading(session, keepingPartAfter: reviewBound) { dialect, server in
            guard let reviewing = dialect as? any AccessReviewing else {
                throw DriverError.unsupported("The accounts of this engine cannot be reviewed.")
            }
            let scope = try await reviewing.accessScope(server, database: session.requiredDatabase)
            let accounts = try await reviewing.accounts(server, scope: scope)
            // Without the memberships nobody knows whom a privilege of a role
            // reaches, so no privilege counts as looked at.
            var gaps: [AccessGap] = []
            let memberships = try await gaps.answer(about: .grants, needing: scope.missingPrivilege ?? "SELECT", on: driver) {
                try await reviewing.reviewedMemberships(server, scope: scope)
            }
            var held = try await reviewing.heldAccess(server, scope: scope)
            for gap in gaps where !held.gaps.contains(gap) { held.gaps.append(gap) }
            return (AccountListing(scope: scope, accounts: accounts), memberships ?? [], held, reviewing.accessRules)
        }
        return AccessReview(listing: listing, memberships: memberships, held: held, rules: rules, readAt: Date())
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

    /// Runs `body` with the side connection, and gives a connection up that
    /// no longer answers, so that the next read connects again.
    ///
    /// With `limit`, each statement that is not answered by then fails, and
    /// `body` can still return what it has.
    func reading<Value: Sendable>(
        _ session: Session, keepingPartAfter limit: Duration? = nil,
        _ body: @escaping @Sendable (any AccountReading, any ActivityQuerying) async throws -> Value
    ) async throws -> Value {
        guard let dialect = session.dialect as? any AccountReading else {
            throw DriverError.unsupported("This engine does not list its accounts.")
        }
        let connection = try await connections.connection(for: session, within: bound)
        // The opening goes on when its caller is stopped, and nothing is to be
        // asked of the server after that.
        try Task.checkCancellation()
        let monitor = MonitorQuerying(session: session, connection: connection)
        let timed = limit.map { TimedQuerying(monitor, within: $0) }
        let server: any ActivityQuerying = if let timed { timed } else { monitor }
        let bound = limit.map { $0 + self.bound } ?? self.bound
        let found: Value?
        do {
            found = try await boundedResult(within: bound, of: { try await body(dialect, server) })
        } catch {
            if let limit, await timed?.ranOut == true {
                await connections.abandon(connection, sessionID: session.id)
                throw ServerActivityMonitor.noAnswer(within: limit)
            }
            if !(error is AccessReadRefused), await !connection.ping() {
                await connections.discard(connection, sessionID: session.id)
            }
            throw error
        }
        guard let found else {
            await connections.abandon(connection, sessionID: session.id)
            throw ServerActivityMonitor.noAnswer(within: bound)
        }
        // The statement that was given up can still be running on it.
        if await timed?.ranOut == true { await connections.abandon(connection, sessionID: session.id) }
        return found
    }
}

/// Answers until a moment and fails from then on, with the error of a limit in
/// time that a server has.
actor TimedQuerying: ActivityQuerying {
    private let server: any ActivityQuerying
    private let end: ContinuousClock.Instant
    private(set) var ranOut = false

    init(_ server: any ActivityQuerying, within bound: Duration) {
        self.server = server
        end = ContinuousClock.now + bound
    }

    func rows(_ statement: String) async throws -> ActivityRows {
        try Task.checkCancellation()
        let left = end - ContinuousClock.now, server = server
        if left > .zero, let answer = try await boundedResult(within: left, of: { try await server.rows(statement) }) { return answer }
        try Task.checkCancellation()
        ranOut = true
        var fields = ServerErrorFields()
        fields.isStop = true
        throw DriverError.queryFailed(message: "The time for this reading is over.", code: nil, fields: fields)
    }

    /// The end of the whole reading comes first where less is left than `limit`.
    func rows(_ statement: String, within limit: Duration) async throws -> ActivityRows? {
        guard limit < end - ContinuousClock.now else { return try await rows(statement) }
        try Task.checkCancellation()
        return try await server.rows(statement, within: limit)
    }
}
