/// One choice of the user designer's grant picker, from
/// `SQLDialect.grantOptions()`.
public struct GrantOption: Sendable, Hashable, Identifiable {
    /// What the grant applies to, which decides whether the designer asks
    /// for a database.
    public enum Scope: Sendable, Hashable {
        /// A privilege on one database.
        case database
        /// Membership in a server role, which holds for the whole server and
        /// names no database.
        case serverRole
    }

    /// The engine's own keyword or role name, written into the statement.
    public let id: String
    public let scope: Scope
    /// The grant gives control over the server itself, so the designer warns
    /// about it and production asks for a typed confirmation that names it.
    public let isHighPrivilege: Bool

    public init(_ id: String, scope: Scope, isHighPrivilege: Bool = false) {
        self.id = id
        self.scope = scope
        self.isHighPrivilege = isHighPrivilege
    }

    /// The text of the picker: the engine's own spelling, which is a keyword
    /// or a name and so is not translated.
    public var label: String { id }

    /// The statement that makes this grant. `database` is ignored by a
    /// server role.
    public func sql(on database: String, to username: String, host: String?, dialect: any SQLDialect) -> String? {
        dialect.grantSQL(privilege: id, on: database, to: username, host: host)
    }
}
