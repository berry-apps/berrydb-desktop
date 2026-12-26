import BerryDriverKit

extension AccountAccess {
    /// The statements that give the account what it holds itself: its roles
    /// and its own privileges, not what comes through a role, from everybody
    /// or with the account. On SQL Server they are for one database, which
    /// the first one enters.
    public func statements(dialect: any AccountReading) -> [String] {
        var statements = databaseUser
            .flatMap { dialect.statement(for: RoleMembership(account.name, in: $0)) }.map { [$0] } ?? []
        for role in roles where AccessEntry.shownRoles(role.path).count == 1 {
            let member = role.path.count > 1 ? role.path[role.path.count - 2] : account.name
            if let sql = dialect.statement(for: RoleMembership(member, in: role.name)) { statements.append(sql) }
        }
        for entry in objects.flatMap(\.entries) where entry.roles.isEmpty && !entry.isEveryone {
            if let sql = dialect.statement(for: entry.grant, scope: scope) { statements.append(sql) }
        }
        if scope.product == .sqlServer, let database = scope.database, !statements.isEmpty {
            statements.insert("USE \(dialect.quoteIdentifier(database))", at: 0)
        }
        return statements
    }
}
