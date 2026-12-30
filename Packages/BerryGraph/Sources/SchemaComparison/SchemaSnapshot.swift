import BerryDriverKit
import BerryStore
import Foundation

/// The tables and views of a database at one time, as one side of a
/// comparison. It holds what the history of a connection keeps for each
/// version of an object, and no rows, no passwords and no names of hosts or
/// users.
public struct SchemaSnapshot: Sendable, Equatable {
    /// Whose spelling the texts have. MySQL and MariaDB share a driver and
    /// write defaults, checks and view queries differently; SQLite and libSQL
    /// have the same catalog.
    public enum Engine: String, Sendable, CaseIterable {
        case postgres, mysql, mariadb, sqlserver, sqlite

        /// Nil for a driver whose rules cannot be read, and so not compared.
        /// `version` tells MariaDB from MySQL: `11.8.2-MariaDB`.
        public init?(driver: DriverID, version: String = "") {
            switch driver {
            case .postgres: self = .postgres
            case .mysql: self = version.range(of: "mariadb", options: .caseInsensitive) == nil ? .mysql : .mariadb
            case .sqlserver: self = .sqlserver
            case .sqlite, .libsql: self = .sqlite
            case .redis, .dynamodb, .mongodb, .qdrant, .elasticsearch: return nil
            }
        }

        /// The engine as far as the driver of a connection tells it, before a
        /// server is asked for its version.
        public var family: Engine { self == .mariadb ? .mysql : self }

        /// A connection then has one schema when it names a database.
        var schemaIsDatabase: Bool { self == .mysql || self == .mariadb }

        /// Whether a backslash in a string belongs to the character behind it,
        /// as in the texts of these servers: `'it\'s'`.
        var readsBackslashes: Bool { self == .mysql || self == .mariadb }

        /// Whether brackets quote no names. They are then a subscript or the
        /// elements of an array, whose pieces count like all others.
        var readsArrays: Bool { self != .sqlserver && self != .sqlite }

        /// The pieces of a text as a server of this engine wrote it.
        func tokens(in sql: String) -> [CatalogToken] {
            CatalogToken.all(in: sql, readsBackslashes: readsBackslashes, readsArrays: readsArrays)
        }

        /// A name as this engine compares it where it takes two that differ in
        /// upper and lower case for one. SQLite does so for ASCII alone
        /// (https://www.sqlite.org/c3ref/stricmp.html). Accents stay, also
        /// where a collation ignores them. It folds for every engine, so
        /// `takesCasesForOne` has to be asked first whether case counts.
        public func folded(_ name: String) -> String {
            guard self == .sqlite else { return name.lowercased() }
            return String(name.map { $0.isASCII ? Character($0.lowercased()) : $0 })
        }

        /// Whether it takes two names that differ in case for one. On SQL
        /// Server the collation of the database decides, and an unknown one
        /// counts as one that tells them apart. It says nothing about accents.
        func takesCasesForOne(collation: String?) -> Bool {
            switch self {
            case .mysql, .mariadb, .sqlite: true
            case .sqlserver: collation?.uppercased().contains("_CI_") == true
            case .postgres: false
            }
        }

        /// Whether the catalog leaves out a table the account has no right
        /// to, instead of listing it
        /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-introduction.html,
        /// https://learn.microsoft.com/en-us/sql/relational-databases/security/metadata-visibility-configuration).
        public var hidesObjectsWithoutRights: Bool {
            switch self {
            case .mysql, .mariadb, .sqlserver: true
            case .postgres, .sqlite: false
            }
        }
    }

    /// Where a snapshot comes from. What the past or a file does not hold
    /// cannot be asked for, which is another thing than a server that refuses
    /// to tell.
    public enum Origin: Sendable, Equatable { case server, history, file }

    /// Why something was not read.
    public enum Unread: Sendable, Equatable {
        /// The account has no right to it. In the server's words.
        case refused(String)
        /// Another error of the server, such as its time limit.
        case failed(String)
        /// The object was listed and then not described: it was dropped in
        /// between, or the server does not describe it to this account.
        case noAnswer
    }

    public struct Object: Sendable, Equatable {
        public let key: SchemaObjectKey
        /// Nil when `unread` says why.
        public let definition: SchemaDefinition?
        public let rules: TableRules?
        public let unread: Unread?
        /// The facts of a past version that its history does not have, named
        /// as in `Gap`.
        public var unrecorded: Set<String> = []
        /// The definition as the schema history writes it, where that differs:
        /// without the length of a type, or with names relative to the search
        /// path. Set only by a reader that was asked for it.
        public var listed: SchemaDefinition?

        public init(key: SchemaObjectKey, definition: SchemaDefinition?, rules: TableRules?, unread: Unread? = nil) {
            self.key = key
            self.definition = definition
            self.rules = rules
            self.unread = unread
        }
    }

    public let engine: Engine
    /// As the server gives it.
    public let version: String
    public let readAt: Date
    /// Those that were asked for, or else those that hold an object.
    public let schemas: [String]
    public let objects: [Object]
    /// Nil when the server did not tell, or the engine has nothing to tell.
    public let facts: CatalogFacts?
    public var origin = Origin.server
    /// The schemas it can tell of, or nil for all. Another schema was not
    /// read or not recorded, which says nothing about whether it exists.
    public var limitedTo: [String]?
    /// Of a past version whose date is no check: from the last check before it
    /// until the one that found the next changes. They can be older than the
    /// date.
    public var unchecked: RecordedSchemaSpan?

    /// Whether it is certain that the account sees every table and view. Nil
    /// for an engine that lists also what an account has no right to.
    public var seesEverything: Bool? { engine.hidesObjectsWithoutRights ? facts?.seesEverything == true : nil }

    /// Whether two columns, or two indexes of a table, cannot have names that
    /// differ in upper and lower case only. The comparison pairs tables by it
    /// too. MySQL and MariaDB can keep `Orders` and `orders` as two tables,
    /// and then the pair is one that a person should see: it is listed unless
    /// the case of names is ignored
    /// (https://dev.mysql.com/doc/refman/8.4/en/identifier-case-sensitivity.html).
    /// Where it is true, `Engine.folded(_:)` gives the text to compare.
    public var takesCasesForOne: Bool { engine.takesCasesForOne(collation: facts?.collation) }

    public init(engine: Engine, version: String, readAt: Date, schemas: [String], objects: [Object], facts: CatalogFacts? = nil) {
        self.engine = engine
        self.version = version
        self.readAt = readAt
        self.schemas = schemas
        self.objects = objects
        self.facts = facts
    }
}

extension BerryStore {
    /// The engine of a connection as far as its driver tells it. Nil for a
    /// connection that is not saved and for a driver whose rules cannot be
    /// read.
    func engine(ofProfile id: UUID) throws -> SchemaSnapshot.Engine? {
        try driverID(ofProfile: id).flatMap(DriverID.init(rawValue:)).flatMap { SchemaSnapshot.Engine(driver: $0) }
    }
}
