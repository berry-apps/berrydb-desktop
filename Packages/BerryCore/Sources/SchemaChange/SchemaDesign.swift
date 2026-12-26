import BerryDriverKit
import Foundation

/// Tables that are edited together. Two copies of one are compared by the
/// `id` of each table, which an edit keeps; a table that only the edited copy
/// has is a new one. The tables are all in one database.
public struct SchemaDesign: Sendable, Equatable {
    public var tables: [TableDesign]
    /// In an edited copy, the ids of the tables of the original that are
    /// removed. Being absent from `tables` is not enough: a table whose id was
    /// lost on the way would be deleted.
    public var dropped: Set<UUID>

    public init(tables: [TableDesign], dropped: Set<UUID> = []) {
        self.tables = tables
        self.dropped = dropped
    }
}

/// The changes of one table, by the step they belong to. With several tables
/// a step is done for all of them before the next begins, since a change of
/// one can need a change of another: a new key needs the index it refers to.
struct TableChanges {
    /// The id of the table.
    var table: UUID
    /// Before everything else and by the names from before the edit. The
    /// text of a table can only be read before other statements change it.
    var rebuilt: [SchemaChange] = []
    var droppedKeys: [SchemaChange] = []
    var droppedIndexes: [SchemaChange] = []
    var droppedTables: [SchemaChange] = []
    var droppedColumns: [SchemaChange] = []
    var renamedParts: [SchemaChange] = []
    var alteredColumns: [SchemaChange] = []
    var created: [SchemaChange] = []
    var addedColumns: [SchemaChange] = []
    var createdIndexes: [SchemaChange] = []
    var addedKeys: [SchemaChange] = []
    var blocked: [BlockedEdit] = []
    var rebuiltIndexes: Set<String> = []
    var convertedColumns: Set<String> = []
    var columnUses: [RemovedColumnUses] = []
}

/// What the tables of a design and their columns are called before and after
/// the change.
struct DesignNames {
    private var renamed: [TableRef: String] = [:]
    private var final: Set<TableRef> = []
    private var dropped: Set<TableRef> = []
    /// By the name the table gets. A new table has no columns before.
    private var columns: [TableRef: (before: ColumnNames?, after: ColumnNames)] = [:]

    init(original: SchemaDesign, edited: SchemaDesign) {
        let originals = Dictionary(original.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        dropped = Set(original.tables.filter { edited.dropped.contains($0.id) }.map(\.plainRef))
        for table in edited.tables where !edited.dropped.contains(table.id) {
            let before = originals[table.id]
            let ref = TableRef(database: table.database, name: table.name)
            final.insert(ref)
            columns[ref] = (before.map { ColumnNames($0.columns) }, ColumnNames(table.columns))
            if let before, before.name != table.name {
                renamed[TableRef(database: before.database, name: before.name)] = table.name
            }
        }
    }

    /// The name a table has once every change has run. With `isKept` the name
    /// was read from the server, and means the table that had it then.
    func after(_ name: String, in database: String?, isKept: Bool) -> String {
        let ref = TableRef(database: database, name: name)
        if !isKept, final.contains(ref) { return name }
        return renamed[ref] ?? name
    }

    /// Whether the name means a table that is removed. `isKept` as above.
    func isDropped(_ name: String, in database: String?, isKept: Bool) -> Bool {
        let ref = TableRef(database: database, name: name)
        return dropped.contains(ref) && (isKept || !final.contains(ref))
    }

    /// The name a column has once every change has run, or the one it had when
    /// the change removes it. `table` is called by its name after the change.
    /// With `isKept` the name was read from the server together with a key,
    /// and means the column that had it then. Any other name means a column
    /// the table will have, and one it only had before stands for that column:
    /// the designer offers the names that are on the server.
    func column(_ name: String, of table: TableRef, isKept: Bool) -> (name: String, isRemoved: Bool) {
        guard let (before, after) = columns[table] else { return (name, false) }
        if !isKept, let id = after.id(of: name), let now = after.byID[id] { return (now, false) }
        guard let id = before?.id(of: name) else { return (name, false) }
        guard let now = after.byID[id] else { return (name, true) }
        return (now.isBlank ? name : now, false)
    }
}

/// Looks columns up by name: the exact one first, since PostgreSQL tells
/// `"a"` from `"A"`, then ignoring case, as the other engines compare them.
struct ColumnNames {
    let byID: [UUID: String]
    private let exact: [String: UUID]
    private let folded: [String: UUID]

    init(_ columns: [ColumnDesign]) {
        byID = Dictionary(columns.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        exact = Dictionary(columns.map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first })
        folded = Dictionary(columns.map { ($0.name.lowercased(), $0.id) }, uniquingKeysWith: { first, _ in first })
    }

    func id(of name: String) -> UUID? { exact[name] ?? folded[name.lowercased()] }
}

extension TableDesign {
    /// The name that a column which was read as part of `before` has in
    /// `now`, or the one it had where it is gone.
    public static func name(_ column: String, from before: TableDesign, in now: TableDesign) -> String {
        guard let id = ColumnNames(before.columns).id(of: column) else { return column }
        return now.columns.first { $0.id == id }?.name ?? column
    }
}
