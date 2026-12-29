import Foundation

/// The dump of a SQLite file, which libSQL keeps the same catalog as. Each
/// object is in `sqlite_schema` as the statement that made it
/// (https://www.sqlite.org/schematab.html), so only the order is made here.
package struct SQLiteSchemaDump: Sendable {
    /// Runs one query and returns its rows.
    package typealias Query = @Sendable (String) async throws -> [[BerryValue]]

    private let query: Query
    private let dialect: any SQLDialect

    package init(dialect: any SQLDialect, query: @escaping Query) {
        self.dialect = dialect
        self.query = query
    }

    /// The objects in the order they were made in, except that a table comes
    /// after the ones it references: indexes and triggers after the rows,
    /// views after the tables.
    package func dump(of objects: [SchemaObject]) async throws -> SchemaDump {
        // An index of a constraint has no statement; its table makes it.
        let rows = try await query(
            "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY rowid"
        )
        let tables = Set(objects.filter { $0.kind == .table }.map(\.name.spelledOut))
        let others = Set(objects.filter { $0.kind != .table }.map(\.name.spelledOut))
        var dump = SchemaDump()
        var found = Set<String>()
        var last: [SchemaDump.Entry] = []
        for row in rows {
            guard let type = row.text(0), let name = row.text(1), let table = row.text(2), let sql = row.text(3) else { continue }
            let entry = SchemaDump.Entry(kind: type.uppercased(), name: name, statements: [sql])
            switch type {
            case "table" where tables.contains(name.spelledOut):
                dump.beforeRows.append(entry)
                if let rows = try await self.rows(of: name) { dump.rows.append(rows) }
            // An index of a chosen table is part of it, though it is not in
            // the list of objects.
            case "index" where tables.contains(table.spelledOut) || others.contains(name.spelledOut): dump.afterRows.append(entry)
            case "view" where others.contains(name.spelledOut): last.append(entry)
            case "trigger" where others.contains(name.spelledOut): last.append(entry)
            default: continue
            }
            found.insert("\(type).\(name.spelledOut)")
        }
        dump.afterRows += last.filter { $0.kind == "VIEW" } + last.filter { $0.kind == "TRIGGER" }
        dump.leftOut = objects.filter { !found.contains("\($0.kind.rawValue).\($0.name.spelledOut)") }.map {
            .init(kind: $0.kind.rawValue, name: $0.name, reason: .notFound)
        }

        let keys = try await SQLiteKeys(dialect: dialect, query: query).foreignKeys(.from(dump.beforeRows.map { TableRef(name: $0.name) }))
        let needs = Dictionary(grouping: keys, by: \.source.name.spelledOut).mapValues { Set($0.map(\.target.name.spelledOut)) }
        dump.beforeRows = DependencyOrder.sorted(dump.beforeRows, by: \.name.spelledOut, needs: needs)
        dump.rows = DependencyOrder.sorted(dump.rows, by: \.name.spelledOut, needs: needs)
        let missing = Set(rows.filter { $0.text(0) == "table" }.compactMap { $0.text(1)?.spelledOut }).subtracting(tables)
        dump.leftOut += keys.filter { missing.contains($0.target.name.spelledOut) }.map {
            .init(kind: "table", name: $0.target.name, reason: .needs($0.source.name))
        }
        return dump
    }

    package func insertRules(for table: TableRef) async throws -> TableInsertRules {
        try await rows(of: table.name)?.rules ?? TableInsertRules()
    }

    package func triggers(of table: TableRef) async throws -> [TableTrigger] {
        let name = dialect.stringLiteral(table.name)
        let rows = try await query("SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND tbl_name = \(name) COLLATE NOCASE")
        return TableTrigger.reading(rows.map { row in [row[0], .text(Self.event(ofTrigger: row.text(1) ?? ""))] })
    }

    /// The word before the table's name; empty when the statement reads in
    /// another way.
    static func event(ofTrigger sql: String) -> String { head(ofTrigger: sql).event }

    /// What stands between the names of a trigger and of its table
    /// (https://www.sqlite.org/lang_createtrigger.html). A trigger without a
    /// timing is a BEFORE one. The timing is nil when the event is none of
    /// SQLite's.
    static func head(ofTrigger sql: String) -> (timing: String?, event: String) {
        let quoted = #""[^"]*(?:""[^"]*)*"|`[^`]*(?:``[^`]*)*`|\[[^\]]*\]|'[^']*(?:''[^']*)*'"#
        let comment = #"--[^\n]*|/\*[\s\S]*?\*/"#
        // Both in one pass: a comment can hold a quote, and a name `--`.
        let plain = sql.replacingOccurrences(of: "(\(quoted))|\(comment)", with: "$1 ", options: .regularExpression)
            .replacingOccurrences(of: quoted, with: "x", options: .regularExpression).uppercased()
        let name = #"TRIGGER\s+(?:IF\s+NOT\s+EXISTS\s+)?(?:\S+\s*\.\s*)?[^\s.]+\s+"#
        let start = #"^\s*CREATE\s+(?:TEMP\s+|TEMPORARY\s+)?"# + name
        guard let found = plain.range(of: start, options: .regularExpression) else { return (nil, "") }
        var words = plain[found.upperBound...].split(maxSplits: 3, whereSeparator: \.isWhitespace).map(String.init)
        var timing = "BEFORE"
        if let first = words.first, ["BEFORE", "AFTER"].contains(first) {
            timing = first
            words.removeFirst()
        } else if words.starts(with: ["INSTEAD", "OF"]) {
            timing = "INSTEAD OF"
            words.removeFirst(2)
        }
        let event = String((words.first ?? "").prefix { $0.isLetter })
        return (TableTrigger.Event(rawValue: event) == nil ? nil : timing, event)
    }

    /// `PRAGMA table_xinfo` lists a generated column with 2 or 3 in `hidden`,
    /// and a hidden one of a virtual table with 1
    /// (https://www.sqlite.org/pragma.html#pragma_table_xinfo).
    private func rows(of table: String) async throws -> SchemaDump.Rows? {
        let columns = try await query("PRAGMA table_xinfo(\(dialect.quoteIdentifier(table)))")
        let written = columns.filter { $0.last == .int(0) }.compactMap { $0.text(1) }
        guard !written.isEmpty else { return nil }
        let list = written.map(dialect.quoteIdentifier).joined(separator: ", ")
        return SchemaDump.Rows(
            name: table, table: TableRef(name: table), query: "SELECT \(list) FROM \(dialect.quoteIdentifier(table))",
            rules: TableInsertRules(generatedColumns: Set(columns.filter { $0.last != .int(0) }.compactMap { $0.text(1) }))
        )
    }

    /// The highest key an AUTOINCREMENT column ever had, which can belong to
    /// a deleted row. SQLite makes `sqlite_sequence` with the first such
    /// table and lets it be written to
    /// (https://www.sqlite.org/autoinc.html).
    package func positions(of dump: SchemaDump) async throws -> [SchemaDump.Entry] {
        guard try await !query("SELECT 1 FROM sqlite_master WHERE name = 'sqlite_sequence'").isEmpty else { return [] }
        let highest = Dictionary(
            try await query("SELECT name, seq FROM sqlite_sequence").compactMap { row in
                row.text(0).flatMap { name in row.integer(1).map { (name.spelledOut, $0) } }
            }, uniquingKeysWith: { first, _ in first }
        )
        return dump.rows.compactMap { rows in
            guard let value = highest[rows.name.spelledOut] else { return nil }
            let name = dialect.stringLiteral(rows.name)
            return .init(kind: "SEQUENCE POSITION", name: rows.name, statements: [
                "DELETE FROM sqlite_sequence WHERE name = \(name)", "INSERT INTO sqlite_sequence (name, seq) VALUES (\(name), \(value))",
            ])
        }
    }
}
