/// A database of a server, as one login meets it.
public struct LoginDatabase: Sendable, Hashable, Identifiable {
    /// Why nothing in it can be read.
    public enum Obstacle: Sendable, Hashable {
        /// The connected account cannot open it.
        case closed
        /// It is not online. The text is the server's word for its state.
        case notOnline(String)
    }

    public var name: String
    /// The login is its owner.
    public var isOwned: Bool
    /// One of the server's own.
    public var isSystem: Bool
    public var obstacle: Obstacle?

    public var id: String { name }

    public init(_ name: String, isOwned: Bool = false, isSystem: Bool = false, obstacle: Obstacle? = nil) {
        self.name = name
        self.isOwned = isOwned
        self.isSystem = isSystem
        self.obstacle = obstacle
    }
}

/// The user a login has in one database.
public struct DatabaseUser: Sendable, Hashable {
    public var database: String
    public var name: String
    /// The roles of the database it is in itself.
    public var roles: [String]
    /// It comes with owning the database, and the server changes neither the
    /// user nor its roles.
    public var isOwner: Bool

    public init(database: String, name: String, roles: [String] = [], isOwner: Bool = false) {
        self.database = database
        self.name = name
        self.roles = roles
        self.isOwner = isOwner
    }
}

/// What one database says about one login.
public struct LoginDatabaseContent: Sendable, Hashable {
    /// Nil when no user of the login was found.
    public var user: DatabaseUser?
    /// The roles that can be given in the database.
    public var roles: [String]
    /// The privilege the reader lacks to see every user of the database. The
    /// server then hides users without an error.
    public var missingPrivilege: String?

    public init(user: DatabaseUser? = nil, roles: [String] = [], missingPrivilege: String? = nil) {
        self.user = user
        self.roles = roles
        self.missingPrivilege = missingPrivilege
    }
}

/// A dialect of an engine that keeps the account that signs in, the login,
/// apart from the user it is in each database. Found with
/// `as? any LoginMapping`.
public protocol LoginMapping: AccountReading {
    /// Whether accounts are made in the database itself, without a login.
    func makesUsersWithoutLogin(_ scope: AccessScope) -> Bool

    /// Every database, also those that cannot be read. `login` is nil for one
    /// that is still to be made.
    func databases(of login: AccountName?, _ server: any ActivityQuerying, scope: AccessScope) async throws -> [LoginDatabase]
    func content(
        of database: String, for login: AccountName?, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> LoginDatabaseContent

    /// The statements that give `login` a user in `database`, unless it has
    /// `user` there, and change the roles of that one to `roles`. Like the
    /// other statements about a database here they run from any database.
    func statements(opening database: String, for login: AccountName, user: DatabaseUser?, roles: Set<String>) -> [String]
    func dropStatement(for user: DatabaseUser) -> String
    /// Gives a user whose login is gone another one. It stays the same user,
    /// with its privileges. Nil for an account of the server.
    func reconnectStatement(for user: AccountName, to login: AccountName) -> String?
    /// The statements that make an account of the current database, for
    /// `makesUsersWithoutLogin`.
    func statements(creatingUser name: String, password: String, roles: Set<String>) -> [String]
}
