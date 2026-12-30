import Foundation

/// How one account signs in, as far as the server tells. It holds no password
/// and no hash of one.
public struct SignInFacts: Sendable, Equatable {
    /// How long the password is valid.
    public enum Expiry: Sendable, Equatable {
        case never
        /// Until then, which can be past.
        case on(Date)
        /// For so many days after each change.
        case after(days: Int)
        /// As long as a setting of the server says: 0 days is never, and nil
        /// means that the server does not give the number.
        case byServerDefault(days: Int?)
        /// It has to be changed before the account can do anything else.
        case expired
    }

    public var account: AccountName
    /// Compared by the server itself, which answers yes or no. Nil where it
    /// was not asked, which is no answer.
    public var hasEmptyPassword: Bool?
    /// Nil where the server does not say.
    public var expiry: Expiry?
    /// Whether the server holds new passwords of the account to its policy.
    /// Nil on an engine without one for each account.
    public var followsPolicy: Bool?

    public init(_ account: AccountName, hasEmptyPassword: Bool? = nil, expiry: Expiry? = nil, followsPolicy: Bool? = nil) {
        self.account = account
        self.hasEmptyPassword = hasEmptyPassword
        self.expiry = expiry
        self.followsPolicy = followsPolicy
    }
}

/// One grant as the catalog lists it, or the grants of one kind that a holder
/// has on objects of a schema, counted by the server.
public struct HeldGrant: Sendable, Equatable {
    /// For a count, the object has the level of what is counted, such as
    /// `table`, and the schema (on MySQL and MariaDB the database), but no
    /// name. The level `schema` always means the schema itself. Tables of the
    /// system are named one by one, because a grant on `pg_authid` or
    /// `mysql.user` is not one of many. A setting of PostgreSQL has the level
    /// `server`, its name, and the class word `PARAMETER`.
    public var grant: AccessGrant
    /// How many objects of that level. Nil for a grant that names its object.
    public var count: Int?
    /// The first of them by name. For columns, their table.
    public var example: String?

    public init(_ grant: AccessGrant, count: Int? = nil, example: String? = nil) {
        self.grant = grant
        self.count = count
        self.example = example
    }
}

/// A database whose code the server trusts.
public struct TrustedDatabase: Sendable, Equatable {
    public var name: String
    /// Whether the owner is an administrator of the server, so that the code
    /// can act as one. Nil where the server does not tell: the owner has no
    /// login of its own, or can be an administrator through a group of Windows.
    public var isOwnerAdministrator: Bool?

    public init(_ name: String, isOwnerAdministrator: Bool?) {
        self.name = name
        self.isOwnerAdministrator = isOwnerAdministrator
    }
}

/// Something the review did not look at. One with the reason `engineHasNone`
/// is no lack: the kind of server does not have the subject at all.
public struct AccessGap: Sendable, Equatable {
    public enum Subject: Sendable, Hashable {
        /// Some accounts, with their roles and grants.
        case accounts
        /// `SignInFacts`.
        case signIn
        /// Grants on the server, on databases, schemas and principals.
        case grants
        /// Grants on tables, columns and routines.
        case tables
        /// The right to start programs of the operating system, where the
        /// server lists it apart from other grants: `xp_cmdshell` and
        /// `sp_OACreate`, by themselves or with all of `master`.
        case programs
        /// Grants on the few functions that reach past the tables, each by its
        /// name: `pg_read_file` opens files of the server, `dblink_connect_u`
        /// signs in elsewhere as the server.
        case files
        /// The right to change single settings of the server for everybody.
        case parameters
        /// `HeldAccess.trustedDatabases`.
        case trustedDatabases
        /// `HeldAccess.later`.
        case laterGrants
        /// What is held inside another database.
        case database(String)
        /// The names of the other databases, so that none of them is a
        /// `database` here.
        case otherDatabases
        /// Who may sign in from where, such as `pg_hba.conf`, and through what:
        /// SQL Server does not list who is in a group of Windows or Entra.
        case signInRules
        /// Kinds of objects and of rights that the review of an engine never
        /// reads, such as large objects, types, default privileges for
        /// functions and CREATE on `pg_catalog` on PostgreSQL, denials on
        /// single tables, columns and routines on MariaDB, or endpoints,
        /// assemblies, certificates and what they hold,
        /// objects of the system and what everybody holds on those that come
        /// with the server on SQL Server. Always `notRead`.
        case otherKinds
    }

    public enum Cause: Sendable, Equatable {
        case reason(Evidence.Reason)
        /// There are more rows than the review reads.
        case beyond(rows: Int)
        /// It is read when a person chooses it.
        case notChosen
        /// The review never reads it.
        case notRead
        /// The server keeps it in a database that this connection cannot read
        /// from here: the logins of Azure SQL Database are in `master`.
        case keptIn(database: String)
    }

    public var subject: Subject
    public var cause: Cause

    public init(_ subject: Subject, _ cause: Cause) {
        self.subject = subject
        self.cause = cause
    }
}

/// What all accounts hold, apart from the memberships that
/// `AccountReading.memberships` lists.
public struct HeldAccess: Sendable, Equatable {
    /// The most rows of one statement that are kept.
    public static let mostRows = 50_000

    public var grants: [HeldGrant]
    /// Those of `grants` that somebody else gave than the owner of the object,
    /// each with its grantor, as far as the server was asked.
    /// `grants` has them without one. A REVOKE by an administrator leaves them.
    package var givenByOthers: [AccessGrant] = []
    public var signIn: [SignInFacts]
    /// The right to grant a role, to oneself as well, from a grant that gives
    /// nothing else: ADMIN without INHERIT and SET on PostgreSQL 16 and later
    /// (https://www.postgresql.org/docs/current/role-attributes.html).
    /// `AccountReading.memberships` leaves such a grant out, also where
    /// another one makes the account a member of the same role.
    public var grantableRoles: [RoleMembership]
    /// What tables and sequences get when they are made.
    public var later: [LaterGrant]
    /// Databases of SQL Server that are TRUSTWORTHY. Where the owner is an
    /// administrator of the server, a `db_owner` can become one too
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/trustworthy-database-property).
    /// `msdb` is one by default.
    public var trustedDatabases: [TrustedDatabase]
    /// Whether the settings of SQL Server let `xp_cmdshell` or `sp_OACreate`
    /// run at present. Nil when that is not known. False does not end the risk
    /// of a grant: whoever may change settings can switch them on.
    public var canStartPrograms: Bool?
    /// The version as the server writes it, where `AccessScope.Product` has
    /// none: on MySQL, MariaDB and SQL Server, where it decides what a
    /// privilege reaches. Nil where the server does not tell it, and for the
    /// services of Azure, whose number does not say what they can do.
    public var version: String?
    /// An empty list means that all of the subjects were read. What an engine
    /// has besides them is `otherKinds`.
    public var gaps: [AccessGap]

    public init(
        grants: [HeldGrant] = [], signIn: [SignInFacts] = [], grantableRoles: [RoleMembership] = [], later: [LaterGrant] = [],
        trustedDatabases: [TrustedDatabase] = [], canStartPrograms: Bool? = nil, version: String? = nil, gaps: [AccessGap] = []
    ) {
        self.grants = grants
        self.signIn = signIn
        self.grantableRoles = grantableRoles
        self.later = later
        self.trustedDatabases = trustedDatabases
        self.canStartPrograms = canStartPrograms
        self.version = version
        self.gaps = gaps
    }

    /// With the gap that `scope` tells of: a server that hides accounts
    /// answers with fewer rows and no error.
    package func limited(by scope: AccessScope) -> HeldAccess {
        guard let privilege = scope.missingPrivilege else { return self }
        let gap = AccessGap(.accounts, .reason(.missingRight(privilege)))
        guard !gaps.contains(gap) else { return self }
        var held = self
        held.gaps.insert(gap, at: 0)
        return held
    }
}

/// A dialect that can say in one pass what every account holds. Found with
/// `as? any AccessReviewing`.
public protocol AccessReviewing: AccountReading {
    /// The reading itself, for `heldAccess`, which callers use. It has to find
    /// out how much of each list the server shows, and to give a gap for what
    /// it did not see. It never selects a password or a hash of one.
    func readHeldAccess(_ server: any ActivityQuerying, scope: AccessScope) async throws -> HeldAccess
    /// `memberships` without the members that nobody signs in as, where the
    /// engine has such: a certificate of SQL Server.
    func reviewedMemberships(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [RoleMembership]
}

extension AccessReviewing {
    public func reviewedMemberships(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [RoleMembership] {
        try await memberships(server, scope: scope)
    }

    /// What every account holds, with a gap where `scope` says that the server
    /// hides accounts from the reader.
    ///
    /// Each statement of `server` has to run outside a transaction: PostgreSQL
    /// takes no other one in it after an error.
    public func heldAccess(_ server: any ActivityQuerying, scope: AccessScope) async throws -> HeldAccess {
        try await readHeldAccess(server, scope: scope).limited(by: scope)
    }
}

extension [AccessGap] {
    /// Two statements about one subject can fail for one cause.
    package mutating func add(_ gap: AccessGap) {
        if !contains(gap) { append(gap) }
    }

    /// The answer to one part of a review. Where the server gives none, the
    /// gap is added and the answer is nil, so that the other parts are read
    /// all the same. An error that ends the whole reading is thrown.
    /// - Parameter right: what the reader lacks when the server refuses, in
    ///   the words of the server.
    package mutating func answer<Value: Sendable>(
        about subject: AccessGap.Subject, needing right: String, on driver: DriverID, _ read: () async throws -> Value
    ) async throws -> Value? {
        do {
            return try await read()
        } catch let refused as AccessReadRefused {
            add(AccessGap(subject, .reason(.missingRight(refused.privilege))))
            return nil
        } catch {
            guard let gap = RoutineGap.reason(for: error, driver: driver) else { throw error }
            // The limit in time is the one the app gave the connection.
            add(AccessGap(subject, .reason(gap == .notReadYet ? .tookTooLong : Evidence.Reason(gap, needing: right))))
            return nil
        }
    }

    /// The first `HeldAccess.mostRows` of `rows`, with a gap where there are
    /// more. The statement asks for one row more than that.
    package mutating func bounded(_ rows: [AccountRow], about subject: AccessGap.Subject) -> [AccountRow] {
        guard rows.count > HeldAccess.mostRows else { return rows }
        add(AccessGap(subject, .beyond(rows: HeldAccess.mostRows)))
        return Array<AccountRow>(rows.prefix(HeldAccess.mostRows))
    }
}
