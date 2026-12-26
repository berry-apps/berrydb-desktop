/// What an account may do to the rows of a database or a schema after a
/// change.
public enum AccessPreset: Sendable, Hashable, CaseIterable {
    /// Reads, and loses what of its own changes rows or tables.
    case readOnly
    /// Reads and changes rows.
    case readWrite
    /// Loses everything of its own.
    case noAccess
}

public struct AccessRequest: Sendable, Hashable {
    public var account: AccountInfo
    /// A database or a schema.
    public var place: AccessObject
    public var preset: AccessPreset
    /// Tables that do not exist yet as well, where the engine keeps that
    /// apart.
    public var includesLater: Bool

    public init(account: AccountInfo, place: AccessObject, preset: AccessPreset, includesLater: Bool = false) {
        self.account = account
        self.place = place
        self.preset = preset
        self.includesLater = includesLater
    }
}

/// One statement and what it changes, in the facts `AccountReading` gives.
public struct AccessEdit: Sendable, Hashable {
    public var sql: String
    public var gives: [AccessGrant]
    /// Privileges and denials that are gone afterwards. Compared by holder,
    /// object, kind and grantor.
    public var takes: [AccessGrant]
    public var joins: [RoleMembership]
    public var leaves: [RoleMembership]

    public init(
        _ sql: String, gives: [AccessGrant] = [], takes: [AccessGrant] = [], joins: [RoleMembership] = [], leaves: [RoleMembership] = []
    ) {
        self.sql = sql
        self.gives = gives
        self.takes = takes
        self.joins = joins
        self.leaves = leaves
    }
}

/// Privileges that objects get when they are made: PostgreSQL's default
/// privileges.
public struct LaterGrant: Sendable, Hashable {
    /// They hold for what this role makes.
    public var maker: AccountName
    /// Nil for every schema.
    public var schema: String?
    public var holder: AccountName
    public var privileges: [String]
    public var isForSequences: Bool
    /// The reader may change them.
    public var isChangeable: Bool

    public init(
        maker: AccountName, schema: String?, holder: AccountName, privileges: [String], isForSequences: Bool = false, isChangeable: Bool = true
    ) {
        self.maker = maker
        self.schema = schema
        self.holder = holder
        self.privileges = privileges
        self.isForSequences = isForSequences
        self.isChangeable = isChangeable
    }
}

/// What a change needs to know beyond accounts, memberships and grants.
public struct AccessChangeFacts: Sendable {
    /// A table, a view or a sequence of an engine whose grants are on each.
    public struct Relation: Sendable, Hashable {
        public var schema: String
        public var name: String
        public var isSequence: Bool
        public var owner: AccountName
        /// The reader has the privileges of the owner.
        public var ownerIsReader: Bool
        /// The reader may give and take the right to read it, and to change it.
        public var isReadGrantable: Bool
        public var isWriteGrantable: Bool
        /// A REVOKE of the reader is one of the owner, and of no other role.
        public var revokesAsOwner: Bool

        /// `revokesAsOwner` is `ownerIsReader` where it is left out.
        public init(
            schema: String, name: String, isSequence: Bool = false, owner: AccountName, ownerIsReader: Bool = true,
            isReadGrantable: Bool = true, isWriteGrantable: Bool = true, revokesAsOwner: Bool? = nil
        ) {
            self.schema = schema
            self.name = name
            self.isSequence = isSequence
            self.owner = owner
            self.ownerIsReader = ownerIsReader
            self.isReadGrantable = isReadGrantable
            self.isWriteGrantable = isWriteGrantable
            self.revokesAsOwner = revokesAsOwner ?? ownerIsReader
        }
    }

    /// The databases or schemas a change can be made in.
    public var places: [AccessObject]
    /// What the reader may pass on. On SQL Server CONTROL stands for all.
    public var passable: [AccessGrant]
    /// The rights the server did not answer about, which it then refuses in
    /// its own words.
    public var unknown: Set<String>
    public var relations: [Relation]
    public var later: [LaterGrant]
    /// The databases and schemas where a REVOKE of the reader is one of the
    /// owner. On SQL Server the database, where the reader is `dbo`.
    public var ownedPlaces: Set<AccessObject>

    public init(
        places: [AccessObject], passable: [AccessGrant] = [], unknown: Set<String> = [], relations: [Relation] = [], later: [LaterGrant] = [],
        ownedPlaces: Set<AccessObject> = []
    ) {
        self.places = places
        self.passable = passable
        self.unknown = unknown
        self.relations = relations
        self.later = later
        self.ownedPlaces = ownedPlaces
    }
}

/// Everything a change is planned from, as it was read.
public struct AccessChangeBasis: Sendable {
    public var accounts: [AccountInfo]
    public var memberships: [RoleMembership]
    /// Of the account, of its roles and of everybody.
    public var grants: [AccessGrant]
    /// The holders whose privileges count without `SET ROLE`.
    public var active: Set<AccountName>
    public var facts: AccessChangeFacts

    public init(
        accounts: [AccountInfo], memberships: [RoleMembership], grants: [AccessGrant], active: Set<AccountName>, facts: AccessChangeFacts
    ) {
        self.accounts = accounts
        self.memberships = memberships
        self.grants = grants
        self.active = active
        self.facts = facts
    }
}

/// The statements for one request, and what they cannot do.
public struct AccessProposal: Sendable {
    public enum Refusal: Sendable, Hashable {
        /// The account is the owner of the database, which has every right.
        case ownsDatabase
        /// The database has a user of the login's name that is not its user.
        case nameIsTaken(String)
        /// See `AccountInfo.hasEmptyHost`.
        case hostIsEmpty
    }

    public var edits: [AccessEdit] = []
    public var refusal: Refusal?
    /// The privileges the reader lacks for the change, in the engine's words.
    public var missing: [String] = []
    /// Privileges that a statement names and perhaps leaves, because the
    /// engine takes back what one role granted and it is not known which one
    /// it takes the reader for.
    public var doubtful: [AccessGrant] = []
    /// Privileges on a wider pattern of databases that the new grant for the
    /// one database may put out of use there: MySQL and MariaDB.
    public var replaced: [AccessGrant] = []
    /// Grants on a wider pattern of databases that come into use in the one
    /// database when it loses its own: MySQL and MariaDB.
    public var uncovered: [AccessGrant] = []
    /// The objects the reader has no right to grant on, by their owner. The
    /// statements leave them out.
    public var leftOut: [AccountName: Int] = [:]
    /// Whose later tables are covered, and whose are not because the reader
    /// has no right to speak for them. Both are empty where the engine covers
    /// later tables by itself.
    public var coveredMakers: [AccountName] = []
    public var uncoveredMakers: [AccountName] = []
    /// What the account, its roles or everybody still gets on later tables.
    public var keptLater: [LaterGrant] = []
    /// What the account itself does not get on later tables any more.
    public var takenLater: [LaterGrant] = []

    public init() {}
}

/// A dialect that can give an account access to a database or a schema and
/// take it back. Found with `as? any AccessChanging`.
public protocol AccessChanging: AccountReading {
    /// Whether `includesLater` makes a difference. Elsewhere a grant on a
    /// database or a schema holds for every table in it, also later.
    var asksAboutLaterTables: Bool { get }

    /// The roles a proposal can put an account into. Their privileges are read
    /// with those of the account, so that what it gets from them is known.
    func joinedRoles(in scope: AccessScope) -> [AccountName]

    /// `readerHolders` are the reader and the roles that count for it.
    func changeFacts(
        _ server: any ActivityQuerying, readerHolders: [AccountName], scope: AccessScope
    ) async throws -> AccessChangeFacts

    /// Reads nothing. Every statement names its privileges one by one.
    func proposal(for request: AccessRequest, basis: AccessChangeBasis, scope: AccessScope) -> AccessProposal
}

extension AccessChanging {
    public func joinedRoles(in scope: AccessScope) -> [AccountName] { [] }
}

extension AccessObject {
    /// Whether this one is inside `place`, a database or a schema.
    public func isInside(_ place: AccessObject) -> Bool {
        level > place.level && database == place.database && (place.schema == nil || schema == place.schema)
    }
}
