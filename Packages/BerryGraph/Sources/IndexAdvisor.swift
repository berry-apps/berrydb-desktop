import BerryDriverKit
import Foundation

/// Index analysis over the DSG + harvested stats: non-unique indexes the
/// server counted no scan of, and tables scanned sequentially far more than by
/// index. Pure — reads only the graph + stats.
public enum IndexAdvisor {
    /// A table needs at least this many sequential scans over this many rows
    /// before "frequent seq scan" is worth flagging (heuristic — the real fix
 /// needs the workload).
    static let minSeqScans = 100
    static let minRows = 1000

    /// `dialect` writes the suggested statements; without one there are none.
    public static func analyze(_ graph: SchemaGraph, dialect: (any SQLDialect)?) -> [Insight] {
        unusedIndexes(graph, dialect: dialect) + sequentialScanHeavy(graph)
    }

    // MARK: - Rules

    /// An index that begins with the columns of a foreign key is left out: the
    /// server may need it to find the rows of the key when a row of the parent
    /// is deleted or its key changes, which may just not have happened yet.
    /// The graph does not tell the method, the condition, the expressions or
    /// the INCLUDE columns of an index, so some that cannot serve the key are
    /// left out too.
    private static func unusedIndexes(_ graph: SchemaGraph, dialect: (any SQLDialect)?) -> [Insight] {
        graph.nodes.values
            .filter { $0.kind == .index && $0.attrs["unused"] == "true" && $0.attrs["unique"] != "true" }
            .sorted { $0.name < $1.name }
            .compactMap { index -> Insight? in
                let table = graph.neighbors(of: index.id, direction: .incoming, kinds: [.hasIndex])
                    .compactMap { graph.nodes[$0] }.first
                guard !servesForeignKey(index, of: table, in: graph) else { return nil }
                let place = table.map { " on \($0.name)" } ?? ""
                return Insight(
                    rule: "index.unused", about: index.name, in: index.database,
                    severity: .warning, category: .index,
                    title: "Unused index \(index.name)",
                    detail: "\(index.name)\(place) has 0 scans in the counters of the server. BerryDB does not "
                        + "know since when they count, so confirm that no rare job needs the index before "
                        + "dropping it. An index that nothing uses only adds write overhead.",
                    targetNode: index.id, targetName: table?.name, targetIndex: index.name,
                    suggestedSQL: dialect?.dropObjectSQL(kind: .index, ref: TableRef(database: index.database, name: index.name))
                )
            }
    }

    private static func servesForeignKey(_ index: GraphNode, of table: GraphNode?, in graph: SchemaGraph) -> Bool {
        guard let table, let columns = index.attrs["columns"]?.components(separatedBy: ",") else { return false }
        return graph.edges(of: table.id, direction: .outgoing, kinds: [.references]).contains { key in
            // Split as those of the index are, so a name with a comma matches.
            !key.pairs.isEmpty && begins(columns, with: key.pairs.flatMap { $0.column.components(separatedBy: ",") })
        }
    }

    /// Whether the first columns of an index are `columns`, in any order.
    private static func begins(_ index: [String], with columns: [String]) -> Bool {
        Set(index.prefix(columns.count)) == Set(columns)
    }

    /// Foreign keys the server has to scan the whole table for: it looks up
    /// the rows of the key whenever a row of the parent is deleted or its key
    /// changes. An index helps when it begins with the columns of the key, in
    /// any order, and covers every row. MySQL and MariaDB make one with the
    /// key (https://dev.mysql.com/doc/refman/8.4/en/create-table-foreign-keys.html).
    /// Where the constraints are not known, the primary key of a SQLite table
    /// may be what begins with the columns, so nothing is said.
    static func unindexedForeignKeys(_ tables: [(ref: TableRef, rules: TableRules)]) -> [Insight] {
        tables.filter { $0.rules.unknown?.contains("constraints") != true }.flatMap { ref, rules in
            rules.foreignKeys.filter { !isIndexed($0.columns, by: rules) }.map { key in
                let table = ref.database.map { "\($0).\(ref.name)" } ?? ref.name
                let columns = key.columns.joined(separator: ", ")
                return Insight(
                    id: "index.unindexed_fk.\(table).\(key.columns.joined(separator: "-"))",
                    severity: .info, category: .index,
                    title: "Foreign key without an index: \(ref.name) (\(columns))",
                    detail: "No index of \(ref.name) starts with \(columns), so deleting a row of "
                        + "\(key.referencedTable ?? "the referenced table") or changing its key reads all of \(ref.name). "
                        + "Joins over the key read it too.",
                    targetName: ref.name, targetSchema: ref.database
                )
            }
        }
        .sorted { $0.id < $1.id }
    }

    private static func isIndexed(_ columns: [String], by rules: TableRules) -> Bool {
        // The key of a SQLite rowid table is no index in its catalog.
        let keys = rules.constraints.filter { $0.kind == .primaryKey }.compactMap(\.columns)
        // GIN, BRIN, a full-text or a columnstore index does not find the
        // rows of one key value.
        let methods: Set<String> = ["BTREE", "HASH", "CLUSTERED", "NONCLUSTERED", "NONCLUSTERED HASH"]
        let indexes = rules.indexes.filter { index in
            index.filter == nil && index.unknown == nil && index.isValid != false
                && index.method.map { methods.contains($0.uppercased()) } ?? true
        }.map { index in index.parts.map { $0.isExpression == true ? "" : $0.text } }
        return (keys + indexes).contains { begins($0, with: columns) }
    }

    private static func sequentialScanHeavy(_ graph: SchemaGraph) -> [Insight] {
        graph.nodes.values
            .filter { $0.kind == .table }
            .sorted { $0.name < $1.name }
            .compactMap { table -> Insight? in
                let seq = Int(table.attrs["seq_scan"] ?? "") ?? 0
                let idx = Int(table.attrs["idx_scan"] ?? "") ?? 0
                let rows = Int(table.attrs["rows"] ?? "") ?? 0
                guard seq >= minSeqScans, rows >= minRows, seq > idx else { return nil }
                return Insight(
                    rule: "index.seq_scan", about: table.name, in: table.database,
                    severity: .info, category: .index,
                    title: "Frequent sequential scans on \(table.name)",
                    detail: "\(table.name) has \(seq) sequential scans vs \(idx) index scans over ~\(rows) "
                        + "rows; a query-driven index may help. Check the workload (EXPLAIN) before adding one.",
                    targetNode: table.id, targetName: table.name
                )
            }
    }
}
