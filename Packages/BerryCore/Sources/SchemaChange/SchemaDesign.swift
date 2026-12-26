import BerryDriverKit
import Foundation

/// Tables that are edited together. Two copies of one are compared by the
/// `id` of each table, which an edit keeps; a table that only the edited copy
/// has is a new one. The tables are all in one database.
public struct SchemaDesign: Sendable, Equatable {
    public var tables: [TableDesign]

    public init(tables: [TableDesign]) { self.tables = tables }
}

/// The changes of one table, by the step they belong to. With several tables
/// a step is done for all of them before the next begins, since a change of
/// one can need a change of another: a new key needs the index it refers to.
struct TableChanges {
    var droppedKeys: [SchemaChange] = []
    var droppedIndexes: [SchemaChange] = []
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

/// What the tables of a design are called before and after the change.
struct DesignNames {
    private var renamed: [TableRef: String] = [:]
    private var final: Set<TableRef> = []

    init(original: SchemaDesign, edited: SchemaDesign) {
        let originals = Dictionary(original.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for table in edited.tables {
            final.insert(TableRef(database: table.database, name: table.name))
            if let before = originals[table.id], before.name != table.name {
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
}
