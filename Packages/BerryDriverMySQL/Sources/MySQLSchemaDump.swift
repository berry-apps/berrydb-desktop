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
                let sql = try await withDefaultsInUTC(ddl(of: object))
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
            setsMode: forBackup || ansiQuotes || dump.beforeRows.contains { $0.statements.contains(where: Self.dependsOnMode) },
            setsZone: forBackup || dump.beforeRows.contains { $0.statements.contains { !Self.zonedDefaults(in: $0).isEmpty } }
        )
        dump.closing = dump.opening.isEmpty ? [] : Self.closing(of: dump.opening)

        // A view can call a function and read another view; a trigger comes
        // last, so that nothing the restore does fires it.
        let triggers = dump.afterRows.filter { $0.kind == "TRIGGER" }
        dump.afterRows.removeAll { $0.kind == "TRIGGER" }
        dump.afterRows += Self.inOrder(views) + triggers
        if wholeDatabase { dump.leftOut += try await events(in: schema) }
        return dump
    }

    public func insertRules(for table: TableRef) async throws -> TableInsertRules { try await insertRules(for: table, rowsIn: []) }

    public func insertRules(for table: TableRef, rowsIn zones: Set<String>) async throws -> TableInsertRules {
        let schema = try await currentSchema(of: [SchemaObject(kind: .table, name: table.name, database: table.database)])
        let found = try await columns(of: [table.name], in: schema)[table.name.spelledOut] ?? Columns()
        var rules = TableInsertRules(generatedColumns: found.generated)
        let timestamps = try await connection.queryAll(
            """
            SELECT COUNT(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = \(MySQLStringLiteral.render(schema))
              AND TABLE_NAME = \(MySQLStringLiteral.render(table.name)) AND DATA_TYPE = 'timestamp'
            """
        ).first?.integer(0)
        guard let timestamps, timestamps > 0 else { return rules }
        let now = try await connection.queryAll("SELECT @@SESSION.time_zone, @@system_time_zone").first
        (rules.opening, rules.closing) = Self.zoneLines(rowsIn: zones, session: now?.text(0) ?? "", system: now?.text(1) ?? "")
        rules.wholeTable = Self.wholeTable(found.selected)
        let object = SchemaObject(kind: .table, name: table.name, database: schema)
        if let printed = try? await ddl(of: object), !Self.zonedDefaults(in: printed).isEmpty {
            rules.wholeTable?.createTable = try await withDefaultsInUTC(printed)
        }
        return rules
    }

    /// The table read again for an export, in UTC as in a backup: an hour
    /// that comes twice stays two, and a server without tables of time zones
    /// takes an offset.
    static func wholeTable(_ columns: [String]) -> TableInsertRules.WholeTable {
        let lines = zoneLines(session: utc, system: "")
        return .init(columns: columns.joined(separator: ", "), opening: lines.opening, closing: lines.closing)
    }

    /// `SET time_zone` can have run since the rows were read, so `zones` goes
    /// before the zone the session has now. Rows of more than one have none
    /// that a file could name.
    static func zoneLines(
        rowsIn zones: Set<String>, session: String, system: String
    ) -> (opening: [String], closing: [String]) {
        guard let zone = zones.first else { return zoneLines(session: session, system: system) }
        let isKnown = zones.count == 1 && !zone.isEmpty
        return isKnown ? zoneLines(session: zone, system: system) : zoneLines(session: "", system: "")
    }

    /// Rows that are in a grid have a TIMESTAMP as a moment, which is the same
    /// in a session of any time zone, or, where the driver did not know its
    /// zone, as the server sent it. For these an export names the time zone.
    /// `system` is only an abbreviation such as `CST`, which no server takes
    /// and which stands for several time zones, so there a comment has to do.
    /// `GMT` is what a server in London says when it starts in winter.
    static func zoneLines(session: String, system: String) -> (opening: [String], closing: [String]) {
        var zone: String? = session
        if session == "SYSTEM" { zone = system == "UTC" ? utc : nil }
        guard let zone, !zone.isEmpty else {
            let name = system.isEmpty ? "unknown" : String(system.prefix(64).filter { !$0.isNewline })
            return (["-- A TIMESTAMP value written without a time zone is in that of the server it comes from: \(name)."], [])
        }
        // As in a backup, so that an import that stops puts them back, too.
        let opening = [saving, savingZone, "SET SESSION time_zone = \(MySQLStringLiteral.render(zone))"]
        return (opening.map { $0 + ";" }, closing(of: opening).map { $0 + ";" })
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
    ///
    /// A TIMESTAMP is converted from the time zone of the session when it is
    /// written and to it when it is read
    /// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html), so the file
    /// has these values, and the defaults of such columns, in UTC. A server
    /// needs no table of time zones for an offset.
    static func opening(
        ansiQuotes: Bool, skipsKeyChecks: Bool = true, setsMode: Bool = true, setsZone: Bool = true
    ) -> [String] {
        let mode = "NO_AUTO_VALUE_ON_ZERO,STRICT_ALL_TABLES,ALLOW_INVALID_DATES" + (ansiQuotes ? ",ANSI_QUOTES" : "")
        var settings: [String] = []
        if skipsKeyChecks { settings.append("SET SESSION foreign_key_checks = 0") }
        if setsMode { settings.append("SET SESSION sql_mode = '\(mode)'") }
        if setsZone { settings += [savingZone, "SET SESSION time_zone = '\(utc)'"] }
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

    static let utc = "+00:00"
    /// Apart from `saving`, by which a restore knows a file of an earlier
    /// version, too.
    private static let savingZone = "SET @berry_time_zone = @@SESSION.time_zone"
    /// The variable outlives the file. One of an earlier version keeps no time
    /// zone, and must not get that of the file before it when it is cut off.
    private static let forgettingZone = "SET @berry_time_zone = NULL"

    public var restoreSettings: SchemaDump.SessionSettings? {
        let zone = ["SET SESSION time_zone = COALESCE(@berry_time_zone, @@SESSION.time_zone)", Self.forgettingZone]
        return .init(saving: Self.saving, puttingBack: zone + Self.closing(of: []))
    }

    /// The last one ends a file of an earlier version, too, see
    /// `RestoredSettings`.
    static func closing(of opening: [String]) -> [String] {
        let zone = opening.contains(savingZone) ? ["SET SESSION time_zone = @berry_time_zone", forgettingZone] : []
        return zone + ["SET SESSION sql_mode = @berry_sql_mode", "SET SESSION foreign_key_checks = @berry_foreign_key_checks"]
    }

    /// The defaults of the TIMESTAMP columns in a CREATE TABLE that name a
    /// time, which the server prints in the time zone of the session. A zero
    /// date is the same in each.
    static func zonedDefaults(in sql: String) -> [NSRange] {
        zonedDefault.matches(in: sql, range: NSRange(sql.startIndex..., in: sql)).map { $0.range(at: 1) }
    }

    private static let zonedDefault = try! NSRegularExpression(
        pattern: #"^ +(?:`(?:[^`]|``)+`|"(?:[^"]|"")+") timestamp\b[^'\n]* DEFAULT '([1-9][^']+)'"#, options: .anchorsMatchLines
    )

    /// A CREATE TABLE as a session in UTC prints it. The session can be that
    /// of the editor, so its time zone is asked with each value.
    private func withDefaultsInUTC(_ sql: String) async throws -> String {
        let text = NSMutableString(string: sql)
        for range in Self.zonedDefaults(in: sql).reversed() {
            let literal = text.substring(with: range)
            let converted = try await connection.queryAll("SELECT \(Self.inUTC("'\(literal)'"))").first?.text(0)
            // An offset has no part of a second, so the fraction is the same.
            if let converted { text.replaceCharacters(in: range, with: String(converted.prefix(19) + literal.dropFirst(19))) }
        }
        return text as String
    }

    /// A TIMESTAMP as text in UTC, whatever the time zone of the session is.
    /// `UNIX_TIMESTAMP` gives what a column stores without a conversion, so
    /// the hour that comes twice in autumn stays two
    /// (https://dev.mysql.com/doc/refman/8.4/en/date-and-time-functions.html#function_unix-timestamp).
    /// It is 0 only for a zero date.
    ///
    /// The time zone is asked in the same statement: a backup on the
    /// connection of the editor takes long, and `SET time_zone` can run there
    /// between two tables.
    static func inUTC(_ timestamp: String) -> String {
        "IF(@@SESSION.time_zone = '\(utc)' OR UNIX_TIMESTAMP(\(timestamp)) = 0, CAST(\(timestamp) AS CHAR), "
            + "CAST('1970-01-01 00:00:00' + INTERVAL UNIX_TIMESTAMP(\(timestamp)) SECOND AS CHAR))"
    }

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
    static func selected(_ column: String, type: String) -> String {
        switch type {
        case "timestamp": "\(inUTC(column)) AS \(column)"
        case "date", "datetime", "time", "year": "CAST(\(column) AS CHAR) AS \(column)"
        default: column
        }
    }

    private struct Columns {
        /// As a SELECT names them, without the generated ones.
        var selected: [String] = []
        var generated: Set<String> = []
    }

    /// By the name of the table.
    private func columns(of tables: [String], in schema: String) async throws -> [String: Columns] {
        let dialect = MySQLDialect()
        // `SELECT *` leaves out an invisible column
        // (https://dev.mysql.com/doc/refman/8.4/en/invisible-columns.html).
        let rows = try await connection.queryAll(
            """
            SELECT TABLE_NAME, COLUMN_NAME, COALESCE(GENERATION_EXPRESSION, '') <> '', LOWER(DATA_TYPE)
            FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = \(MySQLStringLiteral.render(schema))
              AND TABLE_NAME IN (\(tables.map(MySQLStringLiteral.render).joined(separator: ", ")))
            ORDER BY TABLE_NAME, ORDINAL_POSITION
            """
        )
        var found: [String: Columns] = [:]
        for row in rows {
            guard let table = row.text(0), let column = row.text(1) else { continue }
            if row.integer(2) == 1 {
                found[table.spelledOut, default: Columns()].generated.insert(column)
            } else {
                let selected = Self.selected(dialect.quoteIdentifier(column), type: row.text(3) ?? "")
                found[table.spelledOut, default: Columns()].selected.append(selected)
            }
        }
        return found
    }

    private func rows(of tables: [String], in schema: String) async throws -> [SchemaDump.Rows] {
        guard !tables.isEmpty else { return [] }
        let dialect = MySQLDialect()
        let all = try await columns(of: tables, in: schema)
        return tables.compactMap { table in
            guard let found = all[table.spelledOut], !found.selected.isEmpty else { return nil }
            let list = found.selected.joined(separator: ", ")
            return SchemaDump.Rows(
                name: table, table: TableRef(name: table),
                query: "SELECT \(list) FROM \(dialect.qualifiedName(of: TableRef(database: schema, name: table)))",
                rules: TableInsertRules(generatedColumns: found.generated)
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
