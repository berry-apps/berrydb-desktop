import BerryDriverKit

/// What the rows that are already in a table have to meet for a change to
/// succeed. Without it the server refuses the statement.
public struct RowRequirement: Sendable, Hashable {
    /// The columns are named as in the statement.
    public enum Rule: Sendable, Hashable {
        /// A new column takes no NULL and has no default, so there must be
        /// no row.
        case noRows(newColumn: String)
        case noNull(column: String)
        case unique(columns: [String])
        case reference(columns: [String], table: String)
        case check(condition: String)
    }

    /// The statements that look for rows that are in the way, written with
    /// the names the table has before any change.
    public struct Queries: Sendable, Hashable {
        /// One row that says nothing but that there is such a row.
        public let first: String
        /// The rows themselves, at most `RowRequirement.listed`.
        public let list: String
    }

    static let listed = 100

    public let table: TableRef
    /// The name the table has before any change.
    public let tableNow: TableRef
    public let rule: Rule
    /// Nil when the rows cannot be asked before the change, because the
    /// column is not there yet or gets another type.
    public let queries: Queries?
}

extension SchemaServer {
    /// What each statement of one review asks of the rows, by its position.
    public func requirements(of statements: [PlannedStatement], dialect: any SQLDialect) -> [[RowRequirement]] {
        let changes = statements.flatMap(\.changes)
        let usesTop = engine == .sqlserver
        let writer = RowQueryWriter(names: NamesBefore(changes), dialect: dialect, usesTop: usesTop)
        let copyWriter = RowQueryWriter(names: .copying(changes), dialect: dialect, usesTop: usesTop)
        // One change can take several statements.
        var seen: Set<RowRequirement> = []
        return statements.map { statement in
            // The rows are looked at by the statement after it.
            if statement.online == .unvalidated { return [] }
            let all = statement.changes.flatMap { change -> [RowRequirement] in
                guard case .rebuildTable(_, let rebuild) = change else {
                    return [requirement(of: change, writer: writer)].compactMap { $0 }
                }
                // Its rows meet the new rules when they are copied.
                guard statement.sql.hasPrefix(TableRebuild.copies) else { return [] }
                return rebuild.changes.compactMap { requirement(of: $0, writer: copyWriter) }
            }
            return all.filter { seen.insert($0).inserted }
        }
    }

    private func requirement(of change: SchemaChange, writer: RowQueryWriter) -> RowRequirement? {
        guard let table = writer.names.table(of: change) else { return nil }
        switch change {
        case .addColumn(_, let column):
            // InnoDB gives the rows 0 or '' instead
            // (https://dev.mysql.com/doc/refman/8.4/en/data-type-defaults.html).
            if engine == .mysql || engine == .mariadb { return nil }
            guard !column.isNullable, column.defaultValue == nil, !Self.givesValues(column.type) else { return nil }
            return RowRequirement(
                table: change.table, tableNow: table, rule: .noRows(newColumn: column.name), queries: writer.anyRow(of: table)
            )
        case .alterColumn(let ref, let old, let new):
            guard old.isNullable, !new.isNullable else { return nil }
            // Another type leaves a NULL what it is.
            let name = writer.names.renames(of: ref)[new.name] ?? new.name
            return RowRequirement(
                table: ref, tableNow: table, rule: .noNull(column: new.name), queries: writer.nulls(in: name, of: table)
            )
        case .createIndex(let ref, let index):
            return index.isUnique ? uniqueness(of: index.columns, in: ref, now: table, writer: writer) : nil
        case .addKey(let ref, let key):
            return uniqueness(of: key.columns, in: ref, now: table, writer: writer)
        case .addCheck(let ref, let check):
            return RowRequirement(
                table: ref, tableNow: table, rule: .check(condition: check.condition),
                queries: writer.violations(of: check.condition, in: ref, now: table)
            )
        case .addForeignKey(let ref, let key):
            return RowRequirement(
                table: ref, tableNow: table, rule: .reference(columns: key.pairs.map(\.column), table: key.referencedTable),
                queries: writer.orphans(of: key, in: ref, now: table)
            )
        case .createTable, .dropTable, .renameTable, .dropColumn, .renameColumn, .dropIndex, .renameIndex, .dropForeignKey, .dropKey,
             .dropCheck, .renameConstraint, .rebuildTable:
            return nil
        }
    }

    /// That a primary key takes no NULL is asked by the change of its column.
    private func uniqueness(of columns: [String], in ref: TableRef, now table: TableRef, writer: RowQueryWriter) -> RowRequirement {
        let queries = writer.duplicates(
            in: columns.map { writer.names.column($0, of: ref) }, of: table, countsNull: engine == .sqlserver
        )
        return RowRequirement(table: ref, tableNow: table, rule: .unique(columns: columns), queries: queries)
    }

    /// The server numbers or works out the values itself.
    private static func givesValues(_ type: String) -> Bool {
        let words = Set(CatalogToken.all(in: type).map { $0.name.uppercased() })
        return ColumnTypeRules.isSerial(type) || !words.isDisjoint(with: ["IDENTITY", "GENERATED", "AS", "ROWVERSION"])
    }
}

/// Writes the statements of `RowRequirement.Queries`. Each reads one table,
/// or two for a foreign key, and stops at its first row where it can.
private struct RowQueryWriter {
    let names: NamesBefore
    let dialect: any SQLDialect
    let usesTop: Bool

    private func select(_ what: String, _ rest: String, atMost limit: Int) -> String {
        usesTop ? "SELECT TOP (\(limit)) \(what) \(rest)" : "SELECT \(what) \(rest) LIMIT \(limit)"
    }

    private func queries(_ rest: String, list: String = "*", ordered: String = "") -> RowRequirement.Queries {
        .init(first: select("1", rest, atMost: 1), list: select(list, rest + ordered, atMost: RowRequirement.listed))
    }

    private func name(_ table: TableRef) -> String { dialect.qualifiedName(of: table) }

    func anyRow(of table: TableRef) -> RowRequirement.Queries { queries("FROM \(name(table))") }

    func nulls(in column: String, of table: TableRef) -> RowRequirement.Queries {
        queries("FROM \(name(table)) WHERE \(dialect.quoteIdentifier(column)) IS NULL")
    }

    /// NULL is a value like any other only on SQL Server
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/tables/unique-constraints-and-check-constraints).
    func duplicates(in columns: [String?], of table: TableRef, countsNull: Bool) -> RowRequirement.Queries? {
        let known = columns.compactMap { $0 }.map(dialect.quoteIdentifier)
        guard known.count == columns.count, !known.isEmpty else { return nil }
        let list = known.joined(separator: ", ")
        let present = countsNull ? "" : " WHERE " + known.map { "\($0) IS NOT NULL" }.joined(separator: " AND ")
        return queries(
            "FROM \(name(table))\(present) GROUP BY \(list) HAVING COUNT(*) > 1", list: "\(list), COUNT(*)", ordered: " ORDER BY COUNT(*) DESC"
        )
    }

    /// A check lets a row through for which it is NULL. The condition is asked
    /// as it stands, so only while every name in it is there already.
    func violations(of condition: String, in ref: TableRef, now table: TableRef) -> RowRequirement.Queries? {
        guard !names.changesColumns(of: ref) else { return nil }
        return queries("FROM \(name(table)) WHERE NOT (\(condition))")
    }

    /// Rows whose values the parent table does not have. A NULL in one of
    /// them keeps the server from looking, unless the key says MATCH FULL.
    func orphans(of key: ForeignKeySpec, in ref: TableRef, now table: TableRef) -> RowRequirement.Queries? {
        guard key.match == nil, !key.pairs.isEmpty else { return nil }
        let parent = TableRef(database: key.referencedSchema ?? ref.database, name: key.referencedTable)
        var present: [String] = []
        var equal: [String] = []
        for pair in key.pairs {
            guard let column = names.column(pair.column, of: ref) else { return nil }
            let child = "c." + dialect.quoteIdentifier(column)
            present.append("\(child) IS NOT NULL")
            // A column the parent gets in the same review holds no values
            // that could be compared.
            guard names.table(parent) != nil else { continue }
            guard let referenced = names.column(pair.referencedColumn, of: parent) else { return nil }
            equal.append("p.\(dialect.quoteIdentifier(referenced)) = \(child)")
        }
        var rest = "FROM \(name(table)) c WHERE " + present.joined(separator: " AND ")
        // A parent that is made in the same review has no rows.
        if let parentNow = names.table(parent) {
            rest += " AND NOT EXISTS (SELECT 1 FROM \(name(parentNow)) p WHERE \(equal.joined(separator: " AND ")))"
        }
        return queries(rest, list: "c.*")
    }
}
