import BerryDiagram
import BerryDriverKit

/// Chooses the tables of a diagram that is opened from one table, and puts
/// what was read of them together.
enum DiagramModelBuilder {
    /// The most tables shown beside the one the diagram is opened from.
    static let neighbourLimit = 40

    /// The table as foreign keys name it, without the database it was listed
    /// in. A reference with one equals none that a key holds.
    static func ref(of object: SchemaObject) -> TableRef {
        TableRef(database: object.database, name: object.name)
    }

    /// The tables that a key of `keys` joins to `root`, each once: those it
    /// refers to first, then those that refer to it, by name. A parent that
    /// the server does not name is none of them: the keys that lead to such
    /// tables look alike, and one card for all would join strangers.
    static func neighbours(of root: TableRef, in keys: [ForeignKeyConstraint]) -> [TableRef] {
        var known: Set<DiagramNodeID> = [DiagramNodeID(root)]
        func sorted(_ tables: [TableRef]) -> [TableRef] {
            tables
                .map { (id: DiagramNodeID($0), table: $0) }
                .filter { known.insert($0.id).inserted }
                .sorted { ($0.table.name, $0.id.rawValue) < ($1.table.name, $1.id.rawValue) }
                .map(\.table)
        }
        let rootID = DiagramNodeID(root)
        let parents = sorted(keys.filter { $0.isTargetKnown && DiagramNodeID($0.source) == rootID }.map(\.target))
        let children = sorted(keys.filter { DiagramNodeID($0.target) == rootID }.map(\.source))
        return parents + children
    }

    /// The diagram of `tables`. One without an entry in `details` keeps its
    /// card and its lines, and `unread` says on the card why it has no
    /// columns.
    static func model(
        of tables: [TableRef], details: [TableDetail], keys: [ForeignKeyConstraint], unread: DiagramTableState
    ) -> DiagramModel {
        let read = Dictionary(details.map { (DiagramNodeID($0.ref), $0) }, uniquingKeysWith: { first, _ in first })
        var model = DiagramModel(
            details: tables.map { table in
                read[DiagramNodeID(table)] ?? TableDetail(ref: table, columns: [], indexes: [], foreignKeys: [])
            },
            constraints: keys
        )
        for index in model.tables.indices where read[model.tables[index].id] == nil {
            model.tables[index].state = unread
        }
        return model
    }
}
