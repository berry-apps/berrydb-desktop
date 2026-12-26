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

    public func hash(into hasher: inout Hasher) {
        for byte in name.utf8 { hasher.combine(byte) }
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
        /// it had one that is gone, which leaves nobody who can use it.
        case databaseUser(orphaned: Bool)
    }

    public var name: AccountName
    public var kind: Kind
    public var isAdministrator: Bool
    public var canSignIn: Bool
    /// Made by the server for its own work.
    public var isSystem: Bool

    public var id: AccountName { name }

    public init(
        _ name: AccountName, kind: Kind = .password, isAdministrator: Bool = false, canSignIn: Bool = true,
        isSystem: Bool = false
    ) {
        self.name = name
        self.kind = kind
        self.isAdministrator = isAdministrator
        self.canSignIn = canSignIn
        self.isSystem = isSystem
    }
}

/// `member` holds `role`.
public struct RoleMembership: Sendable, Hashable {
    public var member: AccountName
    public var role: AccountName
    /// False when the member has to ask for the role first, with `SET ROLE`,
    /// before its privileges count.
    public var isActive: Bool

    public init(_ member: AccountName, in role: AccountName, isActive: Bool = true) {
        self.member = member
        self.role = role
        self.isActive = isActive
    }
}

/// What a privilege is held on.
public struct AccessObject: Sendable, Hashable {
    public enum Level: Int, Sendable, Hashable, Comparable, CaseIterable {
        case server, database, schema, table, column, routine

        public static func < (one: Level, other: Level) -> Bool { one.rawValue < other.rawValue }
    }

    public var level: Level
    /// On MySQL and MariaDB the text of the grant, which can hold wildcards.
    public var database: String?
    public var schema: String?
    /// The table or the routine.
    public var name: String?
    /// The column, or the arguments of a routine as the engine writes them,
    /// with their parentheses.
    public var column: String?
    /// `FUNCTION` or `PROCEDURE`, where a grant on a routine has to say which.
    public var routineKind: String?

    public init(
        _ level: Level, database: String? = nil, schema: String? = nil, name: String? = nil, column: String? = nil,
        routineKind: String? = nil
    ) {
        self.level = level
        self.database = database
        self.schema = schema
        self.name = name
        self.column = column
        self.routineKind = routineKind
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

    public init(
        _ holder: AccountName, _ privileges: [String], on object: AccessObject, kind: Kind = .granted, isGrantable: Bool = false
    ) {
        self.holder = holder
        self.object = object
        self.kind = kind
        self.privileges = privileges
        self.isGrantable = isGrantable
    }
}

extension AccessGrant {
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
    /// The account the connection signed in with, as the server names it.
    public var reader: AccountName
    /// The one database whose objects are read. Nil when the whole server is.
    public var database: String?
    /// The privilege without which the server hides accounts or grants from
    /// the reader. Its catalog then answers with fewer rows, not an error.
    public var missingPrivilege: String?
    /// Principals every account belongs to.
    public var everyone: [AccountName]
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
        product: Product
    ) {
        self.reader = reader
        self.database = database
        self.missingPrivilege = missingPrivilege
        self.everyone = everyone
        self.product = product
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

    public init(owningCovers: Set<AccessObject.Level>, gates: [AccessObject.Level: String] = [:], administratorIsInherited: Bool = true) {
        self.owningCovers = owningCovers
        self.gates = gates
        self.administratorIsInherited = administratorIsInherited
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
    func statement(for membership: RoleMembership) -> String?
}

extension AccountReading {
    public func rows(_ sql: String, _ server: any ActivityQuerying) async throws -> [AccountRow] {
        let answer = try await server.rows(sql)
        let positions = Dictionary(answer.columns.enumerated().map { ($1.lowercased(), $0) }) { first, _ in first }
        return answer.rows.map { AccountRow(positions: positions, values: $0) }
    }
}

/// A row of a catalog read, by column name.
public struct AccountRow: Sendable {
    let positions: [String: Int]
    let values: [BerryValue]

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
