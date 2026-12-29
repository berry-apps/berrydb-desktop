/// A trigger of a table and the statements that run it.
public struct TableTrigger: Sendable, Hashable {
    public enum Event: String, Codable, Sendable, CaseIterable {
        case insert = "INSERT", update = "UPDATE", delete = "DELETE"
    }

    public let name: String
    public let events: Set<Event>

    public init(name: String, events: Set<Event>) {
        self.name = name
        self.events = events
    }

    /// From rows of a trigger's name and one event.
    public static func reading(_ rows: [[BerryValue]]) -> [TableTrigger] {
        var events: [String: Set<Event>] = [:]
        for row in rows where row.count > 1 {
            guard case .text(let name) = row[0], case .text(let text) = row[1] else { continue }
            events[name, default: []].formUnion(Event(rawValue: text).map { [$0] } ?? Event.allCases)
        }
        return events.map { TableTrigger(name: $0.key, events: $0.value) }.sorted { $0.name < $1.name }
    }
}

/// An introspector of an engine with triggers.
public protocol TableTriggerReading: Introspector {
    /// The triggers that run when a row of `table` is written, without those
    /// that are turned off and those that the server checks its constraints
    /// with. `RowLimits` says whether some can be missing.
    func triggers(of table: TableRef) async throws -> [TableTrigger]

    /// `others` are the tables whose rows a deleted one of `table` can take
    /// with it.
    func rowLimits(of table: TableRef, followedBy others: [TableRef]) async throws -> RowLimits
}

extension TableTriggerReading {
    public func rowLimits(of table: TableRef, followedBy others: [TableRef]) async throws -> RowLimits { RowLimits() }
}

/// What keeps a row of a table from being written back as it was read.
public struct RowLimits: Sendable, Equatable {
    /// Columns the server fills in and refuses a value for, beside those of
    /// `TableInsertRules`: a backup writes these into ordinary columns.
    public var refusedColumns: Set<String> = []
    /// Columns whose values the server changes before the account sees them.
    public var maskedColumns: Set<String> = []
    /// Of the tables asked for, those with rows that a policy can keep from
    /// the account. The action of a foreign key reaches these rows too.
    public var filteredTables: Set<TableRef> = []
    /// Whether a rollback takes back what was written to the table.
    public var followsRollback = true
    /// Whether the catalog can leave out triggers and foreign keys that the
    /// account has no right on, and does not say so.
    public var mayOmitEffects = false
    /// The permission that the account needs to see all of them, where the
    /// server says that it has not got it. Nothing else is read then.
    public var missingPermission: String?
    /// Columns the server sets anew when an UPDATE changes others of the row.
    public var columnsSetOnUpdate: [String] = []
    public var tablesBelow = TablesBelow.none
    /// Those whose action can change the rows that refer. The foreign keys of
    /// the table itself do not include them.
    public var keysBelow: [KeyBelow] = []

    /// Tables whose rows a statement on this one reaches too.
    public enum TablesBelow: Sendable {
        case none
        /// They have the columns of the table, and its key says which of them
        /// a row is in.
        case partitions
        /// They can have more columns, and an INSERT into the table puts no
        /// row into them.
        case inheriting
    }

    /// A foreign key that refers to a table below this one.
    public struct KeyBelow: Sendable, Equatable {
        /// The table with the rows that refer.
        public let source: TableRef
        /// Those it refers to.
        public let columns: [String]
        public let changesRowsOnDelete: Bool

        public init(source: TableRef, columns: [String], changesRowsOnDelete: Bool) {
            self.source = source
            self.columns = columns
            self.changesRowsOnDelete = changesRowsOnDelete
        }
    }

    public init() {}
}

/// The type whose values a column holds, where the type `tableDetail` names
/// is one over it (a domain, an alias type) or lacks what it keeps.
public struct ColumnValueType: Sendable, Equatable {
    /// With its length, or its precision and scale.
    public let name: String
    /// The values of an enumerated type in its order, nil for any other.
    public let labels: [String]?

    public init(name: String, labels: [String]? = nil) {
        self.name = name
        self.labels = labels
    }
}

/// An introspector of an engine where the declared type of a column does not
/// always tell its values.
public protocol ValueTypeReading: Introspector {
    /// By the name of the column. One that is left out holds the values of
    /// its declared type.
    func valueTypes(in table: TableRef) async throws -> [String: ColumnValueType]
}

/// An introspector that reads the checks of one table and nothing else of it,
/// which `TableRulesReading` does with several statements.
public protocol CheckConditionReading: Introspector {
    /// Each check with its condition as the server writes it, and in `extras`
    /// what says whether it is enforced. The condition is nil where the
    /// account may not see it.
    func checkConditions(of table: TableRef) async throws -> [TableCheck]
}
