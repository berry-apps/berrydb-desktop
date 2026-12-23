import BerryDiagram
import BerryDriverKit
import Foundation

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
        let rootID = DiagramNodeID(root)
        let parents = tables(
            keys.filter { $0.isTargetKnown && DiagramNodeID($0.source) == rootID }.map(\.target), besides: [root]
        )
        let children = tables(keys.filter { DiagramNodeID($0.target) == rootID }.map(\.source), besides: [root] + parents)
        return parents + children
    }

    /// Each of `tables` once and by name, without those in `others`.
    static func tables(_ tables: some Sequence<TableRef>, besides others: [TableRef]) -> [TableRef] {
        var known = Set(others.map { DiagramNodeID($0) })
        return tables
            .map { (id: DiagramNodeID($0), table: $0) }
            .filter { known.insert($0.id).inserted }
            .sorted { ($0.table.name, $0.id.rawValue) < ($1.table.name, $1.id.rawValue) }
            .map(\.table)
    }

    /// The keys of both reads, each once, and the tables that turned out to be
    /// partitions, with the parent of the key that shows it.
    ///
    /// PostgreSQL copies a key for every partition of its parent, under a name
    /// of its own. Asked what refers to a partition, it answers with the copy;
    /// asked what keys the child has, with the key as it was declared. Both
    /// are one key, and the declared one is kept.
    static func merge(
        touching: [ForeignKeyConstraint], own: [ForeignKeyConstraint]
    ) -> (keys: [ForeignKeyConstraint], partitionedParents: [DiagramNodeID: TableRef]) {
        let known = Set(own.map(DiagramRelationship.id(of:)))
        let ownOfTable = Dictionary(grouping: own) { DiagramNodeID($0.source) }
        var keys = own
        var parents: [DiagramNodeID: TableRef] = [:]
        for key in touching where !known.contains(DiagramRelationship.id(of: key)) {
            let declared = key.isTargetKnown ? ownOfTable[DiagramNodeID(key.source)]?.first {
                $0.isTargetKnown && $0.target != key.target && $0.pairs == key.pairs
            } : nil
            if let declared {
                parents[DiagramNodeID(key.target)] = declared.target
            } else {
                keys.append(key)
            }
        }
        return (keys, parents)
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

    /// Marks the integer primary keys of SQLite as never NULL. Its catalog
    /// says they may be, as they were not declared NOT NULL, but such a
    /// column is the row's ID, which always has a value
    /// (https://www.sqlite.org/lang_createtable.html#rowid). A primary key of
    /// another type can hold NULL there.
    static func markRowIDs(in model: inout DiagramModel) {
        for table in model.tables.indices {
            let keys = model.tables[table].columns.indices.filter { model.tables[table].columns[$0].isPrimaryKey }
            guard keys.count == 1, let key = keys.first else { continue }
            if model.tables[table].columns[key].type.caseInsensitiveCompare("INTEGER") == .orderedSame {
                model.tables[table].columns[key].isNullable = false
            }
        }
    }
}
