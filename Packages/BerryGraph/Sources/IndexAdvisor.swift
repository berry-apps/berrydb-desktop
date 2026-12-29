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

    /// The statement to drop an index comes only once it was watched for long
    /// enough (`IndexUse.isUnused`), which is never so on a standby.
    ///
    /// An index that begins with the columns of a foreign key is left out: the
    /// server may need it to find the rows of the key when a row of the parent
    /// is deleted or its key changes, which may just not have happened yet.
    /// The graph does not tell the method, the condition, the expressions or
    /// the INCLUDE columns of an index, so some that cannot serve the key are
    /// left out too.
    private static func unusedIndexes(_ graph: SchemaGraph, dialect: (any SQLDialect)?) -> [Insight] {
        graph.nodes.values
            .filter { $0.kind == .index }
            .sorted { $0.name < $1.name }
            .compactMap { index -> Insight? in
                guard let use = IndexUse(attributes: index.attrs), use.hasNoScans else { return nil }
                let table = graph.neighbors(of: index.id, direction: .incoming, kinds: [.hasIndex])
                    .compactMap { graph.nodes[$0] }.first
                let keys = table.map { graph.edges(of: $0.id, direction: .outgoing, kinds: [.references]) } ?? []
                let columns = index.attrs["columns"].map { [$0] } ?? []
                guard isSpare(use, isUnique: index.attrs["unique"] == "true", columns: columns, keys: keys) else { return nil }
                let place = table.map { " on \($0.name)" } ?? ""
                let idle = use.isOnStandby ? "No scans counted on this standby" : "No scans counted yet"
                return Insight(
                    rule: "index.unused", about: index.name, in: index.database,
                    severity: use.isUnused ? .warning : .info, category: .index,
                    title: use.isUnused ? "Unused index \(index.name)" : "\(idle): \(index.name)",
                    detail: "\(index.name)\(place) has \(words(for: use)). \(use.isUnused || use.isOnStandby ? "" : tooEarly)"
                        + advice(isOnStandby: use.isOnStandby),
                    targetNode: index.id, targetName: table?.name, targetIndex: index.name,
                    suggestedSQL: use.isUnused
                        ? dialect?.dropObjectSQL(kind: .index, ref: TableRef(database: index.database, name: index.name)) : nil
                )
            }
    }

    /// Whether an index has no scan and nothing is known that needs it all the
    /// same. `keys` are the foreign keys of its table.
    static func isSpare(_ use: IndexUse, isUnique: Bool, columns: [String], keys: [GraphEdge]) -> Bool {
        // Split as the attribute of a node joins them, so that a name with a
        // comma matches.
        func split(_ names: [String]) -> [String] { names.flatMap { $0.components(separatedBy: ",") } }
        let own = split(columns)
        return use.hasNoScans(isUnique: isUnique) && !keys.contains { key in
            !key.pairs.isEmpty && begins(own, with: split(key.pairs.map(\.column)))
        }
    }

    /// The scans of an index without one, in the words of a finding. No more
    /// is claimed than was read: a server can have counted nothing for one
    /// role or database between two readings.
    static func words(for use: IndexUse) -> String {
        switch use.period {
        case .counted(let since, let wasReset, let watchedSince):
            let counted = "0 scans on this server since the counters \(wasReset ? "were reset" : "began") on \(day(since)) "
                + "(the index may be newer)"
            return watchedSince.map { "\(counted), and in every reading since \(day($0))" } ?? counted
        case .watched(let since):
            return "0 scans on this server in every reading since \(day(since))"
        case .unknown:
            return "0 scans in the counters of this server, and BerryDB does not know since when they count"
        }
    }

    private static let tooEarly = "BerryDB calls an index unused only after \(IndexUse.daysToWatch) days without a scan in "
        + "one counting period. "

    /// What to look at before an index without scans is dropped, whatever the
    /// period. Each server counts the scans of its own queries alone
    /// (https://www.postgresql.org/docs/current/hot-standby.html).
    static func advice(isOnStandby: Bool) -> String {
        "A crash resets the counters, and a server that takes over has its own. Before dropping an index, confirm that "
            + "nothing rare needs it, such as a job at the end of a month or a year, or queries on "
            + (isOnStandby ? "the primary, whose scans this standby does not count." : "a standby, whose scans this server does not count.")
            + " An index that nothing uses only adds write overhead."
    }

    /// Findings are in English, whatever the language of the Mac.
    private static func day(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(locale: Locale(identifier: "en_GB"), calendar: Calendar(identifier: .gregorian))
            .day().month(.abbreviated).year())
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
