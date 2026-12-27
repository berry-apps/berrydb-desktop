import Foundation

/// The statements that make one table, in the pieces a backup writes at
/// different times: the rows go in after `create`, and a key or an index is
/// added once they are there, so a row can come before the one it references
/// and no index is updated row by row.
public struct TableDDLParts: Sendable, Equatable {
    /// Sequences the columns take their values from.
    public var sequences: [String]
    /// CREATE TABLE with its columns: types, nullability, defaults, identity
    /// and generated columns, and no constraint.
    public var create: String
    public var indexes: [String]
    /// Primary key, unique, exclusion and check constraints.
    public var constraints: [String]
    /// Apart from `constraints`, since the key of the other table has to
    /// exist first.
    public var foreignKeys: [String]
    /// Comments and settings that need the rest.
    public var details: [String]

    public init(
        sequences: [String] = [], create: String, indexes: [String] = [], constraints: [String] = [],
        foreignKeys: [String] = [], details: [String] = []
    ) {
        self.sequences = sequences
        self.create = create
        self.indexes = indexes
        self.constraints = constraints
        self.foreignKeys = foreignKeys
        self.details = details
    }

    public var statements: [String] { sequences + [create] + indexes + constraints + foreignKeys + details }
}

/// How INSERT statements for a table must be written so that the server
/// takes the rows as they were read.
public struct TableInsertRules: Sendable, Equatable {
    public enum Identity: Sendable, Equatable {
        case ordinary
        /// PostgreSQL refuses a value for a `GENERATED ALWAYS` identity
        /// column without `OVERRIDING SYSTEM VALUE`
        /// (https://www.postgresql.org/docs/current/sql-insert.html).
        case overridingSystemValue
        /// SQL Server takes a value for an identity column only between
        /// `SET IDENTITY_INSERT … ON` and `OFF`, for one table at a time
        /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-identity-insert-transact-sql).
        case identityInsert
    }

    /// Columns the server fills in itself and refuses a value for.
    public var generatedColumns: Set<String>
    public var identity: Identity
    /// The column `identity` is about.
    public var identityColumn: String?
    /// The lines around an export of the table alone: settings of the session
    /// that the values depend on, and what puts them back. A backup has them
    /// once for the whole file, in `SchemaDump`.
    public var opening: [String]
    public var closing: [String]

    /// How an export reads the table again when the values that `*` gives
    /// depend on a setting of the session.
    public struct WholeTable: Sendable, Equatable {
        /// What stands in the place of `*`.
        public let columns: String
        /// As `opening` and `closing`, for these values.
        public let opening: [String]
        public let closing: [String]
        /// The definition for these settings, where it depends on them.
        public var createTable: String?

        public init(columns: String, opening: [String], closing: [String], createTable: String? = nil) {
            self.columns = columns
            self.opening = opening
            self.closing = closing
            self.createTable = createTable
        }
    }

    /// Nil where `*` is right.
    public var wholeTable: WholeTable?

    public init(
        generatedColumns: Set<String> = [], identity: Identity = .ordinary, identityColumn: String? = nil,
        opening: [String] = [], closing: [String] = [], wholeTable: WholeTable? = nil
    ) {
        self.wholeTable = wholeTable
        self.generatedColumns = generatedColumns
        self.identity = identity
        self.identityColumn = identityColumn
        self.opening = opening
        self.closing = closing
    }
}

/// Everything a backup of a database writes besides the rows, in an order in
/// which each statement finds what it needs.
public struct SchemaDump: Sendable {
    /// One object and the statements that make it.
    public struct Entry: Sendable, Equatable {
        /// "TABLE", "VIEW": the heading of the object in the file.
        public let kind: String
        public let name: String
        public let statements: [String]

        public init(kind: String, name: String, statements: [String]) {
            self.kind = kind
            self.name = name
            self.statements = statements
        }
    }

    /// The rows of one table.
    public struct Rows: Sendable, Equatable {
        public let name: String
        /// The table the INSERT statements name.
        public let table: TableRef
        /// Reads each column the server takes a value for, in a form whose
        /// literal gives the same value back.
        public let query: String
        public let rules: TableInsertRules

        public init(name: String, table: TableRef, query: String, rules: TableInsertRules) {
            self.name = name
            self.table = table
            self.query = query
            self.rules = rules
        }
    }

    /// An object, or a part of one, that the backup does not hold.
    public struct LeftOut: Sendable, Hashable, Codable {
        public enum Reason: Sendable, Hashable, Codable {
            /// This app cannot write the object.
            case notSupported
            /// The file is for one database, and the object is in another.
            case otherDatabase
            /// The definition can hold a password or a key.
            case mayHoldSecret
            /// The object is gone, or this user may not read it.
            case notFound
            /// The object is in the backup and needs this one, which is not.
            case needs(String)
            /// The table is in the backup, but a row security policy hides
            /// rows from this user.
            case hiddenRows
            /// This user may not read how far the counter is, so the restored
            /// one starts again.
            case unknownPosition
        }

        /// In lower-case words, e.g. "foreign table".
        public let kind: String
        public let name: String
        public let reason: Reason

        public init(kind: String, name: String, reason: Reason) {
            self.kind = kind
            self.name = name
            self.reason = reason
        }
    }

    /// The settings `opening` changes, for a restore that stops before the
    /// file's own `closing`.
    public struct SessionSettings: Sendable, Equatable {
        /// The first statement of `opening`, the same in every backup: it
        /// keeps what the session had, or sets what is to hold after the
        /// restore as well.
        public let saving: String
        /// `closing`, or `saving` once more.
        public let puttingBack: [String]

        public init(saving: String, puttingBack: [String]) {
            self.saving = saving
            self.puttingBack = puttingBack
        }
    }

    /// Settings of the session the file is restored on, for the time of the
    /// restore.
    public var opening: [String] = []
    public var beforeRows: [Entry] = []
    public var rows: [Rows] = []
    public var afterRows: [Entry] = []
    /// Puts the settings of `opening` back.
    public var closing: [String] = []
    public var leftOut: [LeftOut] = []
    /// Sequences whose position is written once the rows are read.
    public var sequences: [TableRef] = []

    public init() {}
}

/// An introspector that can describe a database for a backup.
public protocol SchemaDumping: Introspector {
    /// `objects` and what they need, or, with `wholeDatabase`, everything
    /// this app can write, whether it is among `objects` or not. An object
    /// that is not written is in `leftOut`. Without `forBackup` the dump is
    /// for statements alone, which a person may run in a session of their
    /// own: it then changes only the settings those need, and has no trace
    /// of the rows.
    func schemaDump(of objects: [SchemaObject], wholeDatabase: Bool, forBackup: Bool) async throws -> SchemaDump

    /// The statements that set the counters behind `dump`'s tables to where
    /// they are now. Asked after the rows were read, so that a counter is
    /// never behind a row of the backup. `emptyTables` had none.
    func positions(of dump: SchemaDump, emptyTables: Set<TableRef>) async throws -> [SchemaDump.Entry]

    func insertRules(for table: TableRef) async throws -> TableInsertRules

    /// For rows that were read before, whose times without a zone are of
    /// `zones` (`QueryStats.timestampZones`).
    func insertRules(for table: TableRef, rowsIn zones: Set<String>) async throws -> TableInsertRules

    /// Nil on an engine whose backups change no setting that has to be put
    /// back.
    var restoreSettings: SchemaDump.SessionSettings? { get }
}

public extension SchemaDumping {
    var restoreSettings: SchemaDump.SessionSettings? { nil }

    func insertRules(for table: TableRef, rowsIn zones: Set<String>) async throws -> TableInsertRules {
        try await insertRules(for: table)
    }
}

/// Orders things so that each comes after what it needs.
public enum DependencyOrder {
    /// `items` in the order given, except where one needs a later one, which
    /// then moves ahead of it. A circle is broken where it was entered.
    public static func sorted<ID: Hashable>(_ items: [ID], needs: [ID: Set<ID>]) -> [ID] {
        let position = Dictionary(items.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        func needed(by item: ID) -> [ID] {
            (needs[item] ?? []).filter { position[$0] != nil }.sorted { (position[$0] ?? 0) < (position[$1] ?? 0) }
        }
        var result: [ID] = []
        var seen = Set<ID>()
        // An explicit stack: views can be built on each other deeper than a
        // thread's stack goes.
        for item in items where seen.insert(item).inserted {
            var stack = [(item: item, rest: needed(by: item)[...])]
            while let top = stack.last {
                if let next = top.rest.first {
                    stack[stack.count - 1].rest = top.rest.dropFirst()
                    if seen.insert(next).inserted { stack.append((next, needed(by: next)[...])) }
                } else {
                    result.append(top.item)
                    stack.removeLast()
                }
            }
        }
        return result
    }

    /// The same for things that `id` names. Those with one id stay together,
    /// so that none is lost.
    public static func sorted<Item, ID: Hashable>(_ items: [Item], by id: (Item) -> ID, needs: [ID: Set<ID>]) -> [Item] {
        let named = Dictionary(grouping: items, by: id)
        return sorted(items.map(id), needs: needs).flatMap { named[$0] ?? [] }
    }

    /// `items` and everything they need, directly or not.
    public static func closure<ID: Hashable>(of items: some Sequence<ID>, needs: [ID: Set<ID>]) -> Set<ID> {
        var result = Set(items)
        var pending = Array(result)
        while let item = pending.popLast() {
            for next in needs[item] ?? [] where result.insert(next).inserted { pending.append(next) }
        }
        return result
    }
}

/// Reads a catalog row by position; nil and false also stand for a value of
/// another type.
package extension [BerryValue] {
    func text(_ index: Int) -> String? {
        guard indices.contains(index), case .text(let text) = self[index] else { return nil }
        return text
    }

    func integer(_ index: Int) -> Int64? {
        guard indices.contains(index), case .int(let value) = self[index] else { return nil }
        return value
    }

    func flag(_ index: Int) -> Bool {
        guard indices.contains(index) else { return false }
        return self[index] == .bool(true)
    }

    func bytes(_ index: Int) -> Data? {
        guard indices.contains(index), case .bytes(let data) = self[index] else { return nil }
        return data
    }

    /// The one of `list` whose position the value at `index` is.
    func item<Item>(_ index: Int, of list: [Item]) -> Item? {
        guard let place = integer(index).flatMap(Int.init(exactly:)), list.indices.contains(place) else { return nil }
        return list[place]
    }
}

package extension [[BerryValue]] {
    /// The rows of a catalog query that asked for `count` columns, for a
    /// reader that takes them by position. A server or a proxy decides how
    /// many a row really has.
    func requiring(columns count: Int) throws -> [[BerryValue]] {
        guard allSatisfy({ $0.count >= count }) else { throw DriverError.incompleteCatalogAnswer }
        return self
    }
}
