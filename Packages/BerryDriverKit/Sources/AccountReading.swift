import Foundation

/// A principal of a server, as its catalog names it: an account, a role, or
/// the one that stands for everybody.
public struct AccountName: Sendable, Hashable {
    public var name: String
    /// The host part of a MySQL or MariaDB account. Nil on an engine without
    /// one, and empty for a MariaDB role.
    public var host: String?
    /// The database a SQL Server user or database role lives in. Nil for one
    /// that belongs to the whole server.
    public var database: String?
    /// Stands for every account, such as PostgreSQL's PUBLIC.
    public var isEveryone: Bool

    public init(_ name: String, host: String? = nil, database: String? = nil, isEveryone: Bool = false) {
        self.name = name
        self.host = host
        self.database = database
        self.isEveryone = isEveryone
    }

    /// Compared byte by byte, as servers do: `String` takes two spellings of
    /// an accented letter for one, and would show one account the access of
    /// another.
    public static func == (one: AccountName, other: AccountName) -> Bool {
        one.isEveryone == other.isEveryone && one.name.utf8.elementsEqual(other.name.utf8)
            && same(one.host, other.host) && same(one.database, other.database)
    }

    private static func same(_ one: String?, _ other: String?) -> Bool {
        guard let one, let other else { return one == nil && other == nil }
        return one.utf8.elementsEqual(other.utf8)
    }

    /// With the host: on MySQL thousands of accounts can share one name.
    public func hash(into hasher: inout Hasher) {
        for byte in name.utf8 { hasher.combine(byte) }
        // No byte of UTF-8 has this value.
        hasher.combine(UInt8.max)
        for byte in (host ?? "").utf8 { hasher.combine(byte) }
    }

    /// How a list shows it: `app@10.0.0.%`, or the bare name.
    public var text: String {
        guard let host, !host.isEmpty else { return name }
        return "\(name)@\(host)"
    }
}

/// One line of the list of accounts.
public struct AccountInfo: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        /// Signs in with a password the server keeps.
        case password
        case windowsUser, windowsGroup
        case entraUser, entraGroup
        /// Signs in by something else, which the text names: a MySQL
        /// authentication plugin, for example.
        case external(String)
        case role
        /// A SQL Server user of one database without a login. `orphaned` when
        /// it had one that is gone, which leaves nobody who can use it. With
        /// `hasHiddenLogin` it is the login that was not seen.
        case databaseUser(orphaned: Bool)
    }

    public var name: AccountName
    public var kind: Kind
    public var isAdministrator: Bool
    /// True as well where `hasHiddenLogin` leaves it open.
    public var canSignIn: Bool
    /// Made by the server for its own work.
    public var isSystem: Bool
    /// The server does not let anybody drop it.
    public var isPermanent: Bool
    /// A user of a SQL Server database that signs in by the server and not by
    /// the database, where the reader could not see by which login. Nobody can
    /// tell then whether that login is disabled or gone. A user of Windows can
    /// also come in through the login of a group, or without one where the
    /// database is contained.
    public var hasHiddenLogin: Bool

    public var id: AccountName { name }

    public init(
        _ name: AccountName, kind: Kind = .password, isAdministrator: Bool = false, canSignIn: Bool = true,
        isSystem: Bool = false, isPermanent: Bool = false, hasHiddenLogin: Bool = false
    ) {
        self.name = name
        self.kind = kind
        self.isAdministrator = isAdministrator
        self.canSignIn = canSignIn
        self.isSystem = isSystem
        self.isPermanent = isPermanent
        self.hasHiddenLogin = hasHiddenLogin
    }
}

extension AccountInfo {
    /// An account of MySQL or MariaDB whose host is the empty text. It is not
    /// the one at `%`, but MariaDB reads `'app'@''` in a statement as
    /// `'app'@'%'`, so no statement there can name it (`user_maybe_role` in
    /// https://github.com/MariaDB/server/blob/11.4/sql/sql_yacc.yy). MySQL
    /// keeps the empty text (`LEX_USER::init` in
    /// https://github.com/mysql/mysql-server/blob/8.4/sql/table.cc). The
    /// statements for both write `%` for an empty host and would change the
    /// other account, so none is made for one. A role of MariaDB has no host
    /// and is named without.
    public var hasEmptyHost: Bool { kind != .role && !name.isEveryone && name.host?.isEmpty == true }
}

/// `member` holds `role`.
public struct RoleMembership: Sendable, Hashable {
    public var member: AccountName
    public var role: AccountName
    /// False when the member has to ask for the role first, with `SET ROLE`,
    /// before its privileges count.
    public var isActive: Bool
    /// The member may give the role to others.
    public var isGrantable: Bool
    /// The role is active from the member's sign-in on: a default role of
    /// MySQL and MariaDB.
    public var isDefault: Bool
    /// Whether `SET ROLE` lets the member become the role. Nil where a
    /// membership does not say, which is every engine but PostgreSQL 16 and
    /// later.
    public var allowsSetRole: Bool?
    /// Who gave it. PostgreSQL 16 and later keep a membership once for each
    /// giver, and a REVOKE takes that of one alone
    /// (https://www.postgresql.org/docs/current/sql-revoke.html#SQL-REVOKE-NOTES).
    /// Nil where the server does not tell.
    package var giver: Giver?

    package enum Giver: Sendable, Hashable {
        case one(AccountName)
        case several
    }

    public init(
        _ member: AccountName, in role: AccountName, isActive: Bool = true, isGrantable: Bool = false, isDefault: Bool = false,
        allowsSetRole: Bool? = nil
    ) {
        self.member = member
        self.role = role
        self.isActive = isActive
        self.isGrantable = isGrantable
        self.isDefault = isDefault
        self.allowsSetRole = allowsSetRole
    }
}

/// What a privilege is held on.
public struct AccessObject: Sendable, Hashable {
    public enum Level: Int, Sendable, Hashable, Comparable, CaseIterable {
        case server, database, schema, table, column, routine
        /// A login, a user or a role that others hold rights on, such as SQL
        /// Server's IMPERSONATE.
        case principal

        public static func < (one: Level, other: Level) -> Bool { one.rawValue < other.rawValue }
    }

    public var level: Level
    /// On MySQL and MariaDB the text of the grant, which can hold wildcards.
    public var database: String?
    public var schema: String?
    /// The table, the routine or the principal.
    public var name: String?
    /// The column, or the arguments of a routine as the engine writes them,
    /// with their parentheses.
    public var column: String?
    /// The word a statement needs in front of the name: `FUNCTION` or
    /// `PROCEDURE`, or the class of a principal, such as `LOGIN`.
    public var classWord: String?

    public init(
        _ level: Level, database: String? = nil, schema: String? = nil, name: String? = nil, column: String? = nil,
        classWord: String? = nil
    ) {
        self.level = level
        self.database = database
        self.schema = schema
        self.name = name
        self.column = column
        self.classWord = classWord
    }

    public static let server = AccessObject(.server)
}

/// Privileges one holder has on one object, as the catalog lists them.
public struct AccessGrant: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case granted, denied, owned }

    public var holder: AccountName
    public var object: AccessObject
    public var kind: Kind
    /// In the engine's words. Empty for an owner.
    public var privileges: [String]
    /// The holder may pass them on.
    public var isGrantable: Bool
    /// Who gave them, on an engine that keeps the same privilege once for
    /// each giver: PostgreSQL and SQL Server. Nil for the owner of the object,
    /// in whose name an administrator grants.
    public var grantor: AccountName?

    public init(
        _ holder: AccountName, _ privileges: [String], on object: AccessObject, kind: Kind = .granted, isGrantable: Bool = false,
        grantor: AccountName? = nil
    ) {
        self.holder = holder
        self.object = object
        self.kind = kind
        self.privileges = privileges
        self.isGrantable = isGrantable
        self.grantor = grantor
    }
}

extension AccessGrant {
    /// `grants` without who gave them, so that a privilege that two gave is
    /// there once.
    public static func withoutGrantors(_ grants: [AccessGrant]) -> [AccessGrant] {
        let plain = grants.map { given -> AccessGrant in
            var grant = given
            grant.grantor = nil
            return grant
        }
        return gathered(plain).map { all -> AccessGrant in
            var grant = all
            var seen: Set<String> = []
            grant.privileges = all.privileges.filter { seen.insert($0).inserted }
            return grant
        }
    }

    /// Grants of one holder on one object that differ in their privileges
    /// alone, as one. Catalogs list each privilege in a row of its own.
    public static func gathered(_ grants: [AccessGrant]) -> [AccessGrant] {
        var order: [AccessGrant] = []
        var privileges: [AccessGrant: [String]] = [:]
        for grant in grants {
            var key = grant
            key.privileges = []
            if privileges[key] == nil { order.append(key) }
            privileges[key, default: []] += grant.privileges
        }
        return order.map { key in
            var grant = key
            grant.privileges = privileges[key] ?? []
            return grant
        }
    }
}

/// What a reading covers and what it leaves out.
public struct AccessScope: Sendable, Equatable {
    /// The account whose rights the connection has, as the server names it.
    public var reader: AccountName
    /// The account whose password the connection signed in with. Another than
    /// `reader` where PostgreSQL gives the session a role of its own, and for
    /// a user that SQL Server keeps in its database.
    public var signIn: AccountName
    /// The one database whose objects are read. Nil when the whole server is.
    public var database: String?
    /// The privilege without which the server hides accounts or grants from
    /// the reader. Its catalog then answers with fewer rows, not an error.
    public var missingPrivilege: String?
    /// Principals every account belongs to.
    public var everyone: [AccountName]
    /// False when an account has to ask for them with `SET ROLE` first.
    public var everyoneIsActive: Bool
    /// Which server speaks the dialect, for a reader that has to tell.
    public var product: Product

    public enum Product: Sendable, Hashable {
        case postgres(version: Int)
        /// `matchesWildcards` is false under `partial_revokes`, where `%` and
        /// `_` in the database of a grant are ordinary characters
        /// (https://dev.mysql.com/doc/refman/8.4/en/partial-revokes.html).
        case mysql(matchesWildcards: Bool), mariadb
        case sqlServer, azureSQLDatabase
    }

    public init(
        reader: AccountName, database: String? = nil, missingPrivilege: String? = nil, everyone: [AccountName] = [],
        everyoneIsActive: Bool = true, product: Product, signIn: AccountName? = nil
    ) {
        self.reader = reader
        self.signIn = signIn ?? reader
        self.database = database
        self.missingPrivilege = missingPrivilege
        self.everyone = everyone
        self.everyoneIsActive = everyoneIsActive
        self.product = product
    }

    /// The connection signed in with `account`, or acts as it.
    public func isReader(_ account: AccountName) -> Bool { account == reader || account == signIn }

    private var matchesWildcards: Bool {
        switch product {
        case .mysql(let matches): matches
        case .mariadb: true
        case .postgres, .sqlServer, .azureSQLDatabase: false
        }
    }

    /// Whether a grant on the database `name` can hold in others too, since
    /// it has a wildcard that is not escaped. See `covers`.
    public func isPattern(_ name: String) -> Bool {
        guard matchesWildcards else { return false }
        var isEscaped = false
        for scalar in name.unicodeScalars {
            if !isEscaped, scalar == "_" || scalar == "%" { return true }
            isEscaped = scalar == "\\" && !isEscaped
        }
        return false
    }

    /// Whether a grant on the database `pattern` holds in `database`. On
    /// MySQL and MariaDB `%` and `_` are wildcards there, and `\` makes one
    /// an ordinary character
    /// (https://dev.mysql.com/doc/refman/8.4/en/grant.html#grant-quoting).
    /// Compared here, since the server's `LIKE` reads the backslash by the
    /// `sql_mode`.
    public func covers(_ pattern: String, database: String) -> Bool {
        guard matchesWildcards, pattern.utf8.contains(where: { $0 == UInt8(ascii: "%") || $0 == UInt8(ascii: "_") }) else {
            return pattern == database
        }
        var reached: Set<Int> = [0]
        let name = Array(database.unicodeScalars)
        var isEscaped = false
        for scalar in pattern.unicodeScalars {
            if scalar == "\\", !isEscaped {
                isEscaped = true
                continue
            }
            if scalar == "%", !isEscaped {
                reached = Set((reached.min() ?? name.count + 1)..<(name.count + 1))
            } else {
                let isAny = scalar == "_" && !isEscaped
                reached = Set(reached.filter { $0 < name.count && (isAny || name[$0] == scalar) }.map { $0 + 1 })
            }
            if reached.isEmpty { return false }
            isEscaped = false
        }
        return reached.contains(name.count)
    }
}

/// How an engine's privileges reach the objects below them.
public struct AccessRules: Sendable {
    /// Owning an object of one of these levels gives every right to the
    /// objects inside it.
    public var owningCovers: Set<AccessObject.Level>
    /// The privilege on a containing object without which nothing in it can
    /// be reached.
    public var gates: [AccessObject.Level: String]
    /// Roles give away the power of an administrator with their other
    /// privileges. False on PostgreSQL, where it takes `SET ROLE`
    /// (https://www.postgresql.org/docs/current/role-membership.html).
    public var administratorIsInherited: Bool
    /// What a denial stops.
    public var denials: Denials
    /// Privileges that let their holder empty a table with `TRUNCATE`.
    public var emptiesTables: Set<String>

    public enum Denials: Sendable, Hashable {
        /// Every grant of the privilege, whoever holds it, and nothing for an
        /// administrator: SQL Server's DENY.
        case everyGrant
        /// The denied holder's own privilege on the whole server, and that of
        /// an administrator too: MySQL's partial revokes. What a role or a
        /// grant on the database gives is not touched
        /// (https://dev.mysql.com/doc/refman/8.4/en/partial-revokes.html).
        ///
        /// DENY of MariaDB is another thing: it beats every grant of its
        /// holder, and one to PUBLIC those of all. `AccountReading` does not
        /// read it, and a resolver that got it would leave too much standing.
        case ownServerGrant
    }

    public init(
        owningCovers: Set<AccessObject.Level>, gates: [AccessObject.Level: String] = [:], administratorIsInherited: Bool = true,
        denials: Denials = .everyGrant, emptiesTables: Set<String> = []
    ) {
        self.owningCovers = owningCovers
        self.gates = gates
        self.administratorIsInherited = administratorIsInherited
        self.denials = denials
        self.emptiesTables = emptiesTables
    }
}

/// The server refused a catalog that only holders of `privilege` may read.
public struct AccessReadRefused: Error, Sendable, Equatable {
    public let reader: String?
    public let privilege: String

    public init(reader: String?, privilege: String) {
        self.reader = reader
        self.privilege = privilege
    }
}

/// A dialect that can say who holds which privilege. Found with
/// `as? any AccountReading`. Every statement only reads the catalog. The
/// answers are facts as the server stores them; `AccessResolver` in BerryCore
/// follows the roles.
public protocol AccountReading: SQLDialect {
    var accessRules: AccessRules { get }

    /// `database` is the one the person works in, nil for the connection's.
    func accessScope(_ server: any ActivityQuerying, database: String?) async throws -> AccessScope
    func accounts(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccountInfo]
    func memberships(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [RoleMembership]
    func grants(to holders: [AccountName], _ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccessGrant]
    /// Every holder's privileges on `table`, on its columns, and on what
    /// contains it.
    func grants(on table: TableRef, _ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccessGrant]

    /// The statement that makes `grant` again, or nil where the engine has
    /// none. `scope` tells servers of one dialect apart.
    func statement(for grant: AccessGrant, scope: AccessScope) -> String?
    /// The statements that make `memberships` again: those of one account
    /// and, on SQL Server, of its database user.
    func statements(for memberships: [RoleMembership]) -> [String]
    /// The statement that drops `account`, or nil for one that this
    /// statement cannot name: an account of a single database, one the server
    /// keeps, or one with an empty host.
    func dropStatement(for account: AccountInfo) -> String?
}

extension AccountReading {
    public func rows(_ sql: String, _ server: any ActivityQuerying) async throws -> [AccountRow] {
        AccountRow.all(of: try await server.rows(sql))
    }

    /// Nil when `limit` passes before the answer is there.
    package func rows(_ sql: String, _ server: any ActivityQuerying, within limit: Duration) async throws -> [AccountRow]? {
        try await server.rows(sql, within: limit).map { AccountRow.all(of: $0) }
    }
}

/// A row of a catalog read, by column name.
public struct AccountRow: Sendable {
    let positions: [String: Int]
    let values: [BerryValue]

    static func all(of answer: ActivityRows) -> [AccountRow] {
        let positions = Dictionary(answer.columns.enumerated().map { ($1.lowercased(), $0) }) { first, _ in first }
        return answer.rows.map { AccountRow(positions: positions, values: $0) }
    }

    private func value(_ column: String) -> BerryValue? {
        guard let position = positions[column], position < values.count else { return nil }
        return values[position]
    }

    /// Nil for NULL and for a column the answer does not have. MySQL sends
    /// some names of its catalog as bytes.
    public func text(_ column: String) -> String? {
        switch value(column) {
        case .bytes(let data)?: String(data: data, encoding: .utf8)
        case .null?, nil: nil
        case let value?: value.displayString
        }
    }

    public func flag(_ column: String) -> Bool {
        switch value(column) {
        case .bool(let flag)?: flag
        case .int(let number)?: number != 0
        default: ["1", "t", "true", "y", "yes"].contains(text(column)?.lowercased() ?? "")
        }
    }

    /// Words joined with commas in one value.
    public func list(_ column: String) -> [String] {
        (text(column) ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
