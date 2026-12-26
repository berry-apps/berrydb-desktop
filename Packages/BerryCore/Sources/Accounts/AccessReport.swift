import BerryDriverKit

extension AccountAccess {
    /// What the account holds itself, not through a role, from everybody or
    /// with the account.
    private var ownGrants: [AccessGrant] {
        objects.flatMap(\.entries).filter { $0.roles.isEmpty && !$0.isEveryone }.map(\.grant)
    }

    private var ownMemberships: [RoleMembership] { memberships.filter { !$0.role.isEveryone } }

    /// Whether `statements(dialect:)` has any, without building them.
    public var hasStatements: Bool {
        if !ownMemberships.isEmpty { return true }
        return objects.contains { $0.entries.contains { $0.roles.isEmpty && !$0.isEveryone } }
    }

    /// The statements that give the account what it holds itself: its roles
    /// and its own privileges. Those of SQL Server are for the server, which
    /// takes them in `master` alone
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/grant-server-permissions-transact-sql),
    /// and then for one database.
    public func statements(dialect: any AccountReading) -> [String] {
        guard scope.product == .sqlServer, let database = scope.database else {
            return dialect.statements(for: ownMemberships) + ownGrants.compactMap { dialect.statement(for: $0, scope: scope) }
        }
        func part(of name: String, _ memberships: [RoleMembership], _ grants: [AccessGrant]) -> [String] {
            let statements = dialect.statements(for: memberships) + grants.compactMap { dialect.statement(for: $0, scope: scope) }
            return statements.isEmpty ? [] : ["USE \(dialect.quoteIdentifier(name))"] + statements
        }
        let grants = ownGrants
        return part(of: "master", ownMemberships.filter { $0.role.database == nil }, grants.filter { $0.holder.database == nil })
            + part(of: database, ownMemberships.filter { $0.role.database != nil }, grants.filter { $0.holder.database != nil })
    }
}
