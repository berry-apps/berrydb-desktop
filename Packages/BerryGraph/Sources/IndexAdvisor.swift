import BerryDriverKit
import Foundation

/// What is known of the use and the need of an index, in the words of a tool.
public enum IndexAdvisor {
    /// Whether an index has no scan and nothing is known that needs it all the
    /// same. `keys` are the foreign keys of its table.
    static func isSpare(_ use: IndexUse, isUnique: Bool, columns: [String], keys: [GraphEdge]) -> Bool {
        // Split as the attribute of a node joins them, so that a name with a
        // comma matches.
        func split(_ names: [String]) -> [String] { names.flatMap { $0.components(separatedBy: ",") } }
        let parts = split(columns)
        return use.hasNoScans(isUnique: isUnique) && !keys.contains { mayServe(split($0.pairs.map(\.column)), parts: parts) }
    }

    /// Whether the server may look through an index for the rows with a value in
    /// each of `columns`. It is enough that one of `parts`, those of its key, is
    /// one of them: PostgreSQL 17 and 18.7 take an index on
    /// `(status, customer_id)` to check the key of `customer_id`, with a skip
    /// scan (https://www.postgresql.org/docs/18/indexes-multicolumn.html) or by
    /// reading all of the index, which is still smaller than the table. Nor has
    /// it to cover every row: 18.7 takes one with
    /// `WHERE customer_id IS NOT NULL`. Such a check may just not have been made
    /// while the uses were counted, so what is in doubt is kept.
    static func mayServe(_ columns: [String], parts: [String]) -> Bool { !Set(parts).isDisjoint(with: columns) }

    /// The uses of an index without one, in the words of a finding. "Scans" are
    /// only those of a server that counts them (`IndexUse.scans`). No more
    /// is claimed than was read: a server can have counted nothing for one
    /// role or database between two readings.
    static func words(for use: IndexUse) -> String {
        switch use.period {
        case .counted(let since, let wasReset, let watchedSince):
            let counted = "0 scans on this server since the counters \(wasReset ? "were reset" : "began") on \(day(since)) "
                + "(the index may be newer)"
            return watchedSince.map { "\(counted), and in every reading since \(day($0))" } ?? counted
        case .watched(let since):
            return "0 uses counted on this server in every reading since \(day(since))"
        case .unknown:
            return "0 uses in the counters of this server, and BerryDB does not know since when they count"
        }
    }

    /// What to look at before an index without scans is dropped, whatever the
    /// period. Each server counts the scans of its own queries alone
    /// (https://www.postgresql.org/docs/current/hot-standby.html).
    static func advice(isOnStandby: Bool) -> String {
        "A crash resets the counters, and a server that takes over has its own. Before dropping an index, confirm that "
            + "nothing rare needs it, such as a job at the end of a month, a quarter or a year, or queries on "
            + (isOnStandby
                ? "the primary, whose scans this standby does not count."
                : "a standby, whose scans this server does not count and which loses the index as well.")
            // https://www.postgresql.org/docs/current/catalog-pg-statistic.html,
            // https://www.postgresql.org/docs/current/sql-dropindex.html
            + " On PostgreSQL the statistics of an expression go with its index, which can change how queries run, and DROP INDEX "
            + "locks the whole table; DROP INDEX CONCURRENTLY does not, but cannot run in a transaction."
    }

    /// Findings are in English, whatever the language of the Mac.
    private static func day(_ date: Date) -> String { FindingWords.Speech(.english).day(date) }

    /// Whether the first columns of an index are `columns`, in any order.
    private static func begins(_ index: [String], with columns: [String]) -> Bool {
        Set(index.prefix(columns.count)) == Set(columns)
    }

    /// Under which earlier versions stored that a person dismissed the finding.
    static func unindexedKeyID(of columns: [String], in table: TableRef) -> String {
        Insight.ids(rule: "index.unindexed_fk", about: "\(table.name).\(columns.joined(separator: "-"))", in: table.database)[0]
    }

    /// Whether an index finds the rows with one value in each of `columns`,
    /// which it does when it begins with them, in any order, and covers every
    /// row.
    static func isIndexed(_ columns: [String], by rules: TableRules) -> Bool {
        // The key of a SQLite rowid table is no index in its catalog.
        let keys = rules.constraints.filter { $0.kind == .primaryKey }.compactMap(\.columns)
        return keys.contains { begins($0, with: columns) }
            || rules.indexes.contains { $0.isValid != false && finds(columns, by: $0) }
    }

    static func finds(_ columns: [String], by index: TableRules.Index) -> Bool {
        // GIN, BRIN, a full-text or a columnstore index does not find the
        // rows of one key value.
        let methods: Set<String> = ["BTREE", "HASH", "CLUSTERED", "NONCLUSTERED", "NONCLUSTERED HASH"]
        // A hash is of all its columns together
        // (https://dev.mysql.com/doc/refman/8.4/en/index-btree-hash.html,
        // https://learn.microsoft.com/en-us/sql/relational-databases/in-memory-oltp/indexes-for-memory-optimized-tables).
        if index.method?.uppercased().hasSuffix("HASH") == true, index.parts.count != columns.count { return false }
        return index.filter == nil && index.unknown == nil && index.method.map { methods.contains($0.uppercased()) } ?? true
            && begins(index.parts.map { $0.isExpression == true ? "" : $0.text }, with: columns)
    }

    /// Leaves out what keeps values unique, serves a constraint or may serve a
    /// foreign key. An index is not spare either where the rules do not say which
    /// constraints and keys there are.
    static func isSpare(_ index: TableRules.Index, in rules: TableRules) -> Bool {
        Set(rules.unknown ?? []).isDisjoint(with: ["constraints", "foreign_keys", "indexes"])
            && !index.isUnique && !hasDuty(index, in: rules)
            && !rules.foreignKeys.contains { mayServe($0.columns, parts: index.parts.map(\.text)) }
    }

    /// Whether a constraint or the order of the rows rests on an index, so
    /// that it is there for more than its lookups.
    static func hasDuty(_ index: TableRules.Index, in rules: TableRules) -> Bool {
        // The index of a constraint has its name. MySQL calls that of a
        // primary key PRIMARY and no other one
        // (https://dev.mysql.com/doc/refman/8.4/en/create-table.html), and
        // SQLite makes up a name
        // (https://www.sqlite.org/fileformat2.html#intschema).
        if index.name == "PRIMARY" || index.name.hasPrefix("sqlite_autoindex_") { return true }
        if rules.constraints.contains(where: { $0.kind != .check && $0.name == index.name }) { return true }
        // SQL Server keeps the rows in a clustered index
        // (https://learn.microsoft.com/en-us/sql/relational-databases/indexes/clustered-and-nonclustered-indexes-described).
        // PostgreSQL has two marks: for replication, and for the order that
        // CLUSTER puts the rows in.
        return index.method?.hasPrefix("CLUSTERED") == true
            || !Set(index.properties ?? []).isDisjoint(with: ["REPLICA IDENTITY", "CLUSTER"])
    }
}
