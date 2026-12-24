import BerryDiagram
import BerryDriverKit
import Foundation

/// Chooses the tables of a diagram that is opened from one table, and puts
/// what was read of them together.
enum DiagramModelBuilder {
    /// The most tables shown beside the one the diagram is opened from, and
    /// the most that are added at once.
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
        return parents + tables(children(of: root, in: keys), besides: parents)
    }

    /// The tables with a key of `keys` that refers to `table`, by name.
    static func children(of table: TableRef, in keys: [ForeignKeyConstraint]) -> [TableRef] {
        tables(keys.filter { DiagramNodeID($0.target) == DiagramNodeID(table) }.map(\.source), besides: [table])
    }

    /// Each of `tables` once and by name, without those in `others`.
    static func tables(_ tables: some Sequence<TableRef>, besides others: [TableRef]) -> [TableRef] {
        var known = Set(others.map { DiagramNodeID($0) })
        return tables
            .map { (id: DiagramNodeID($0), order: $0.name.naturalOrder, table: $0) }
            .filter { known.insert($0.id).inserted }
            .sorted { ($0.order, $0.id.rawValue) < ($1.order, $1.id.rawValue) }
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

    /// The table with its column marked as never NULL when it is the ID of
    /// the row. SQLite's catalog says that such a column may be NULL, as it
    /// was not declared NOT NULL.
    ///
    /// That is a primary key of the one type INTEGER, unless it was declared
    /// as INTEGER PRIMARY KEY DESC, which makes it an ordinary column that
    /// can hold NULL, like a primary key of any other type
    /// (https://www.sqlite.org/lang_createtable.html#rowid). Only an ordinary
    /// column needs an index to be a key. With UNIQUE beside it the row's ID
    /// has such an index too and stays as the catalog says.
    static func markingRowID(in table: TableDetail) -> TableDetail {
        let keys = table.columns.filter(\.isPrimaryKey)
        guard keys.count == 1, let key = keys.first, key.declaredType.caseInsensitiveCompare("INTEGER") == .orderedSame,
              !table.indexes.contains(where: { $0.name.hasPrefix("sqlite_autoindex_") && $0.columns == [key.name] })
        else { return table }
        let columns = table.columns.map { column in
            guard column.isPrimaryKey else { return column }
            return ColumnInfo(
                name: column.name, declaredType: column.declaredType, isNullable: false, defaultValue: column.defaultValue,
                isPrimaryKey: true
            )
        }
        return TableDetail(
            ref: table.ref, columns: columns, indexes: table.indexes, foreignKeys: table.foreignKeys, uniqueKeys: table.uniqueKeys
        )
    }
}
