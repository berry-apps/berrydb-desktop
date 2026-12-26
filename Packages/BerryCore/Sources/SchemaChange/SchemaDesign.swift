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
}

/// What the tables of a design are called before and after the change.
struct DesignNames {
    private var renamed: [TableRef: String] = [:]
    private var final: Set<TableRef> = []
    private var dropped: Set<TableRef> = []
    /// By the name a table had and by the one it gets: what its renamed
    /// columns are called now, and nil for a removed one. A name that another
    /// column has taken is not in here.
    private var columns: [TableRef: [String: String?]] = [:]

    init(original: SchemaDesign, edited: SchemaDesign) {
        let originals = Dictionary(original.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        dropped = Set(original.tables.filter { edited.dropped.contains($0.id) }.map(\.plainRef))
        for table in edited.tables where !edited.dropped.contains(table.id) {
            final.insert(TableRef(database: table.database, name: table.name))
            if let before = originals[table.id], before.name != table.name {
                renamed[TableRef(database: before.database, name: before.name)] = table.name
            }
        }
        for table in edited.tables where !edited.dropped.contains(table.id) {
            guard let before = originals[table.id] else { continue }
            let now = Dictionary(table.columns.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            let taken = Set(now.values)
            var changed: [String: String?] = [:]
            for column in before.columns where !taken.contains(column.name) {
                let name = now[column.id]
                // A cleared name stays what it was until there is another.
                if name?.isBlank != true { changed.updateValue(name, forKey: column.name) }
            }
            guard !changed.isEmpty else { continue }
            columns[TableRef(database: before.database, name: before.name)] = changed
            columns[TableRef(database: table.database, name: table.name)] = changed
        }
    }

    /// What a column of another table is called once every change has run, or
    /// nil when it is removed.
    func column(_ name: String, of table: String, in database: String?) -> String? {
        let changed = columns[TableRef(database: database, name: table)] ?? [:]
        guard let now = changed[name] else { return name }
        return now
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
}
