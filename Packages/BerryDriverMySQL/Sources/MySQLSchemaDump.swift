import BerryDriverKit
import Foundation

/// MySQL and MariaDB print the whole definition of an object, so a backup
/// only needs the order and what the definitions leave open. Names are
/// written without the database: the file is restored into the current one,
/// and a name with its database would change the original instead.
extension MySQLIntrospector: SchemaDumping {
    public func schemaDump(of objects: [SchemaObject], wholeDatabase: Bool, forBackup: Bool) async throws -> SchemaDump {
        let schema = try await currentSchema(of: objects)
        let elsewhere = objects.filter { ($0.database ?? schema) != schema }
        let objects = objects.filter { ($0.database ?? schema) == schema }
        let kinds = try await connection.queryAll(
            "SELECT TABLE_NAME, TABLE_TYPE, ENGINE FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(MySQLStringLiteral.render(schema))"
        )
        // MariaDB lists a sequence among the tables.
        let sequences = Set(kinds.filter { $0.text(1) == "SEQUENCE" }.compactMap { $0.text(0)?.spelledOut })
        let remote = Set(kinds.filter { Self.mayHoldPassword(engine: $0.text(2)) }.compactMap { $0.text(0)?.spelledOut })
        let known = Set(kinds.compactMap { $0.text(0)?.spelledOut })
        let writable = known.subtracting(sequences).subtracting(remote)
        let tables = objects.filter { $0.kind == .table && writable.contains($0.name.spelledOut) }.map(\.name)
        let chosen = Set(tables.map(\.spelledOut))
        let parents = try await foreignKeyParents(of: chosen, in: schema)
        let needs = Dictionary(grouping: parents.filter { $0.schema == schema }, by: \.table.spelledOut)
            .mapValues { Set($0.map(\.parent.spelledOut)) }
        var dump = SchemaDump()

        var views: [(name: String, sql: String)] = []
        for object in objects {
            switch object.kind {
            case .table where sequences.contains(object.name.spelledOut):
                dump.beforeRows.insert(
                    .init(kind: "SEQUENCE", name: object.name, statements: [try await sequenceDDL(object.name, in: schema)]), at: 0
                )
                dump.sequences.append(TableRef(database: schema, name: object.name))
            case .table where remote.contains(object.name.spelledOut):
                dump.leftOut.append(.init(kind: "table", name: object.name, reason: .mayHoldSecret))
            case .table where !known.contains(object.name.spelledOut):
                dump.leftOut.append(.init(kind: "table", name: object.name, reason: .notFound))
            case .table:
                let sql = try await ddl(of: object)
                dump.beforeRows.append(.init(
                    kind: "TABLE", name: object.name, statements: [forBackup ? sql : Self.withoutNextNumber(sql)]
                ))
            case .view: views.append((object.name, try await ddl(of: object)))
            case .function, .procedure, .trigger: dump.afterRows.append(try await routine(object))
            case .index: dump.leftOut.append(.init(kind: "index", name: object.name, reason: .notFound))
            }
        }
        // A sequence stays ahead of the table that takes its values from it.
        dump.beforeRows = dump.beforeRows.filter { $0.kind == "SEQUENCE" }
            + DependencyOrder.sorted(dump.beforeRows.filter { $0.kind == "TABLE" }, by: \.name.spelledOut, needs: needs)
        dump.rows = try await rows(of: DependencyOrder.sorted(tables, by: \.spelledOut, needs: needs), in: schema)
        let missing = parents.filter { $0.schema != schema || !chosen.contains($0.parent.spelledOut) }
            .map { (name: $0.schema == schema ? $0.parent : "\($0.schema).\($0.parent)", table: $0.table) }
        dump.leftOut += missing.map { .init(kind: "table", name: $0.name, reason: .needs($0.table)) }
        dump.leftOut += elsewhere.map { (kind: $0.kind.rawValue, name: "\($0.database ?? "").\($0.name)") }
            .filter { object in !missing.contains { $0.name == object.name } }
            .map { .init(kind: $0.kind, name: $0.name, reason: .otherDatabase) }

        let ansiQuotes = try await usesANSIQuotes()
        var made = Set<String>()
        let isEachParentThere = missing.isEmpty && dump.beforeRows.filter { $0.kind == "TABLE" }.allSatisfy {
            made.insert($0.name.spelledOut)
            return made.isSuperset(of: needs[$0.name.spelledOut] ?? [])
        }
        dump.opening = Self.opening(
            ansiQuotes: ansiQuotes, skipsKeyChecks: forBackup || !isEachParentThere,
            setsMode: forBackup || ansiQuotes || dump.beforeRows.contains { $0.statements.contains(where: Self.dependsOnMode) }
        )
        dump.closing = dump.opening.isEmpty ? [] : Self.closing

        // A view can call a function and read another view; a trigger comes
        // last, so that nothing the restore does fires it.
        let triggers = dump.afterRows.filter { $0.kind == "TRIGGER" }
        dump.afterRows.removeAll { $0.kind == "TRIGGER" }
        dump.afterRows += Self.inOrder(views) + triggers
        if wholeDatabase { dump.leftOut += try await events(in: schema) }
        return dump
    }

    public func insertRules(for table: TableRef) async throws -> TableInsertRules {
        let schema = try await currentSchema(of: [SchemaObject(kind: .table, name: table.name, database: table.database)])
        return try await rows(of: [table.name], in: schema).first?.rules ?? TableInsertRules()
    }

    /// The number of an AUTO_INCREMENT column is part of the table's
    /// definition; only a sequence of MariaDB needs setting
    /// (https://mariadb.com/kb/en/setval/).
    public func positions(of dump: SchemaDump, emptyTables: Set<TableRef>) async throws -> [SchemaDump.Entry] {
        var entries: [SchemaDump.Entry] = []
        for sequence in dump.sequences {
            let row = try await connection.queryAll("SELECT next_not_cached_value FROM \(MySQLDialect().qualifiedName(of: sequence))").first
            guard let value = row?.integer(0) else { continue }
            entries.append(.init(kind: "SEQUENCE POSITION", name: sequence.name, statements: [
                "SELECT SETVAL(\(MySQLDialect().quoteIdentifier(sequence.name)), \(value), 0)",
            ]))
        }
        return entries
    }

    // MARK: - Settings

    /// As `mysqldump` does: no check of a key whose table comes later, and a
    /// 0 stays 0 in an AUTO_INCREMENT column
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_auto_value_on_zero).
    /// The mode is strict, so that a value a column cannot hold is reported
    /// and not changed, and without the modes that refuse a date such as
    /// '0000-00-00', which the source may hold.
    /// SHOW CREATE quotes names the way of the reading session's mode.
    static func opening(ansiQuotes: Bool, skipsKeyChecks: Bool = true, setsMode: Bool = true) -> [String] {
        let mode = "NO_AUTO_VALUE_ON_ZERO,STRICT_ALL_TABLES,ALLOW_INVALID_DATES" + (ansiQuotes ? ",ANSI_QUOTES" : "")
        var settings: [String] = []
        if skipsKeyChecks { settings.append("SET SESSION foreign_key_checks = 0") }
        if setsMode { settings.append("SET SESSION sql_mode = '\(mode)'") }
        return settings.isEmpty ? [] : [saving] + settings
    }

    /// A mode decides whether a default such as '0000-00-00' or '2026-02-30'
    /// is taken, and what a backslash in a text means
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html).
    static func dependsOnMode(_ sql: String) -> Bool {
        sql.contains("\\")
            || sql.range(of: #"DEFAULT '(0000|\d{4}-00|\d{4}-\d\d-(00|29|30|31))"#, options: .regularExpression) != nil
    }

    /// The options of the table follow the last column on a line of their
    /// own, the engine first. A line break in a comment is written as `\n`.
    static func withoutNextNumber(_ sql: String) -> String {
        sql.replacingOccurrences(
            of: #"(?m)^(\) (?:/\*.*?\*/ )?ENGINE=\w+) AUTO_INCREMENT=\d+"#, with: "$1", options: .regularExpression
        )
    }

    private static let saving =
        "SET @berry_foreign_key_checks = @@SESSION.foreign_key_checks, @berry_sql_mode = @@SESSION.sql_mode"

    public var restoreSettings: SchemaDump.SessionSettings? { .init(saving: Self.saving, puttingBack: Self.closing) }

    static let closing = [
        "SET SESSION sql_mode = @berry_sql_mode", "SET SESSION foreign_key_checks = @berry_foreign_key_checks",
    ]

    private func usesANSIQuotes() async throws -> Bool {
        try await connection.queryAll("SELECT @@SESSION.sql_mode").first?.text(0)?.contains("ANSI_QUOTES") ?? false
    }

    private func currentSchema(of objects: [SchemaObject]) async throws -> String {
        if let schema = objects.lazy.compactMap(\.database).first ?? defaultDatabase { return schema }
        guard let schema = try await connection.queryAll("SELECT DATABASE()").first?.text(0) else {
            throw DriverError.queryFailed(message: "No database selected", code: nil)
        }
        return schema
    }

    // MARK: - Objects

    /// The definition of a FEDERATED table holds the user and the password for
    /// the other server
    /// (https://dev.mysql.com/doc/refman/8.4/en/federated-create-connection.html),
    /// and those of the CONNECT and SPIDER tables of MariaDB can
    /// (https://mariadb.com/kb/en/connect-mysql-table-type-accessing-mysqlmariadb-tables/,
    /// https://mariadb.com/kb/en/spider-storage-engine-overview/).
    static func mayHoldPassword(engine: String?) -> Bool {
        ["FEDERATED", "CONNECT", "SPIDER"].contains(engine?.uppercased() ?? "")
    }

    private func sequenceDDL(_ name: String, in schema: String) async throws -> String {
        let ref = MySQLDialect().qualifiedName(of: TableRef(database: schema, name: name))
        guard let sql = try await connection.queryAll("SHOW CREATE SEQUENCE \(ref)").first?.text(1) else {
            throw DriverError.queryFailed(message: "Cannot fetch DDL of \(name)", code: nil)
        }
        return sql
    }

    /// A routine and a trigger keep the mode they were made in, which SHOW
    /// CREATE gives beside the text
    /// (https://dev.mysql.com/doc/refman/8.4/en/show-create-procedure.html).
    private func routine(_ object: SchemaObject) async throws -> SchemaDump.Entry {
        let kind = object.kind.rawValue.uppercased()
        let name = MySQLDialect().qualifiedName(of: object.ref)
        let row = try await connection.queryAll("SHOW CREATE \(kind) \(name)").first
        guard let row, let sql = row.text(2) else {
            throw DriverError.queryFailed(message: "Cannot fetch DDL of \(object.name)", code: nil)
        }
        let mode = MySQLStringLiteral.render(row.text(1) ?? "")
        return .init(kind: kind, name: object.name, statements: [
            "SET @berry_dump_mode = @@SESSION.sql_mode, SESSION sql_mode = \(mode)", sql, "SET SESSION sql_mode = @berry_dump_mode",
        ])
    }

    /// Neither server says on every version which view reads which, but the
    /// text of a view quotes each name in it. A column with the name of a
    /// view only adds an order nobody needs.
    static func inOrder(_ views: [(name: String, sql: String)]) -> [SchemaDump.Entry] {
        let dialect = MySQLDialect()
        let needs = Dictionary(grouping: views, by: \.name.spelledOut).mapValues { named in
            Set(views.map(\.name).filter { name in
                named.contains { $0.sql.contains(dialect.quoteIdentifier(name)) || $0.sql.contains("\"\(name)\"") }
            }.map(\.spelledOut))
        }
        return DependencyOrder.sorted(views, by: \.name.spelledOut, needs: needs).map {
            .init(kind: "VIEW", name: $0.name, statements: [$0.sql])
        }
    }

    /// The date and time types are read as text: the driver hands on a time
    /// and a year as their bytes on the wire, and no `Date` holds the date
    /// '0000-00-00'
    /// (https://dev.mysql.com/doc/refman/8.4/en/date-and-time-types.html).
    private static func selected(_ column: String, type: String) -> String {
        switch type {
        case "date", "datetime", "timestamp", "time", "year": "CAST(\(column) AS CHAR) AS \(column)"
        default: column
        }
    }

    private func rows(of tables: [String], in schema: String) async throws -> [SchemaDump.Rows] {
        guard !tables.isEmpty else { return [] }
        let dialect = MySQLDialect()
        // `SELECT *` leaves out an invisible column
        // (https://dev.mysql.com/doc/refman/8.4/en/invisible-columns.html).
        let columns = try await connection.queryAll(
            """
            SELECT TABLE_NAME, COLUMN_NAME, COALESCE(GENERATION_EXPRESSION, '') <> '', LOWER(DATA_TYPE)
            FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = \(MySQLStringLiteral.render(schema))
              AND TABLE_NAME IN (\(tables.map(MySQLStringLiteral.render).joined(separator: ", ")))
            ORDER BY TABLE_NAME, ORDINAL_POSITION
            """
        )
        var written: [String: [String]] = [:], generated: [String: Set<String>] = [:]
        for row in columns {
            guard let table = row.text(0), let column = row.text(1) else { continue }
            if row.integer(2) == 1 {
                generated[table.spelledOut, default: []].insert(column)
            } else {
                written[table.spelledOut, default: []].append(Self.selected(dialect.quoteIdentifier(column), type: row.text(3) ?? ""))
            }
        }
        return tables.compactMap { table in
            guard let list = written[table.spelledOut]?.joined(separator: ", ") else { return nil }
            return SchemaDump.Rows(
                name: table, table: TableRef(name: table),
                query: "SELECT \(list) FROM \(dialect.qualifiedName(of: TableRef(database: schema, name: table)))",
                rules: TableInsertRules(generatedColumns: generated[table.spelledOut] ?? [])
            )
        }
    }

    // MARK: - What is left out

    private func foreignKeyParents(
        of tables: Set<String>, in schema: String
    ) async throws -> [(table: String, schema: String, parent: String)] {
        try await connection.queryAll(
            """
            SELECT DISTINCT TABLE_NAME, REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME FROM information_schema.KEY_COLUMN_USAGE
            WHERE TABLE_SCHEMA = \(MySQLStringLiteral.render(schema)) AND REFERENCED_TABLE_NAME IS NOT NULL
            ORDER BY TABLE_NAME, REFERENCED_TABLE_NAME
            """
        ).compactMap { row in
            guard let table = row.text(0), tables.contains(table.spelledOut), let other = row.text(1), let parent = row.text(2) else { return nil }
            return (table, other, parent)
        }
    }

    /// An event of a restored copy would start to run at once, beside the
    /// one of the original.
    private func events(in schema: String) async throws -> [SchemaDump.LeftOut] {
        try await connection.queryAll(
            "SELECT EVENT_NAME FROM information_schema.EVENTS WHERE EVENT_SCHEMA = \(MySQLStringLiteral.render(schema)) ORDER BY EVENT_NAME"
        ).compactMap { row in row.text(0).map { .init(kind: "event", name: $0, reason: .notSupported) } }
    }
}
