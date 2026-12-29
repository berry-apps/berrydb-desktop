import BerryDriverKit
import Foundation

extension MySQLIntrospector: TableRulesReading {
    public func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        try await rulesWithoutKeys(of: refs, looks: TableLooks())
    }

    /// `information_schema` for all of `refs` at once. SHOW CREATE TABLE has
    /// more, but takes one statement per table, so only a few tables are asked
    /// for with it, see `tablesWithHiddenIndexes`.
    public func rulesWithoutKeys(of refs: [TableRef], looks: TableLooks) async throws -> [TableRef: TableRules] {
        let resolved = try await resolvedPairs(refs)
        guard !resolved.isEmpty else { return [:] }
        let tables = resolved.map(\.table)
        let shape = try await catalogShape()
        var rules: [String: TableRules] = [:]
        var collations: [String: String] = [:]
        var partitioned: [TableRef] = []
        var hidden = MySQLHiddenColumns()

        let condition = Self.condition(tables, "TABLE_SCHEMA", "TABLE_NAME")
        for row in try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, TABLE_COLLATION, TABLE_TYPE, ENGINE, CREATE_OPTIONS
            FROM information_schema.TABLES WHERE \(condition)
            """
        ) {
            guard let table = Self.table(row) else { continue }
            var facts = TableRules()
            facts.collation = row.text(2)
            // Of MariaDB (https://mariadb.com/kb/en/system-versioned-tables/).
            var options = row.text(3)?.uppercased() == "SYSTEM VERSIONED" ? ["WITH SYSTEM VERSIONING"] : []
            // Another one than the usual can lack foreign keys and
            // transactions (https://dev.mysql.com/doc/refman/8.4/en/storage-engines.html).
            // A view has none.
            if let engine = row.text(4), engine.uppercased() != "INNODB" { options.append("ENGINE = \(engine)") }
            facts.options = options.isEmpty ? nil : options
            rules[table] = facts
            collations[table] = row.text(2)
            if row.text(5)?.contains("partitioned") == true, let name = row.text(1) {
                partitioned.append(TableRef(database: row.text(0), name: name))
            }
        }
        for (table, option) in try await partitioning(of: partitioned) {
            let options = rules[table]?.options ?? []
            rules[table]?.options = options + [option]
        }
        for row in try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, VIEW_DEFINITION, CHECK_OPTION, SECURITY_TYPE, VERSION()
            FROM information_schema.VIEWS WHERE \(condition)
            """
        ) {
            guard let table = Self.table(row) else { continue }
            // Empty for an account without SHOW VIEW
            // (https://dev.mysql.com/doc/refman/8.4/en/information-schema-views-table.html).
            let text = row.text(2) ?? ""
            rules[table]?.viewText = text.isEmpty ? nil : text
            if text.isEmpty {
                rules[table]?.unknown = ["view_text"]
            } else {
                rules[table]?.viewRelease = MySQLVersion.release(row.text(5))
            }
            let options = Self.viewOptions(check: row.text(3), security: row.text(4))
            rules[table]?.options = options.isEmpty ? nil : options
        }
        let expression = shape.contains("COLUMNS.GENERATION_EXPRESSION") ? "GENERATION_EXPRESSION" : "NULL"
        for row in try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME, COLLATION_NAME, COLUMN_COMMENT, EXTRA, \(expression)
            FROM information_schema.COLUMNS WHERE \(condition) ORDER BY TABLE_SCHEMA, TABLE_NAME, ORDINAL_POSITION
            """
        ) {
            guard let table = Self.table(row), let name = row.text(2) else { continue }
            hidden.list(name, of: table)
            let facts = Self.column(
                name, collation: row.text(3) == collations[table] ? nil : row.text(3), comment: row.text(4),
                extra: row.text(5) ?? "", expression: row.text(6).map(shape.expression)
            )
            if !facts.isPlain { rules[table]?.columns.append(facts) }
        }
        for (table, index) in try await indexes(condition, shape: shape) {
            if index.isUnique {
                // The server keeps a unique constraint as its index alone.
                let columns = index.parts.contains { $0.isExpression == true } ? nil : index.parts.map(\.text)
                rules[table]?.constraints.append(
                    .init(name: index.name, kind: index.name == "PRIMARY" ? .primaryKey : .unique, columns: columns)
                )
            }
            rules[table]?.indexes.append(index)
            hidden.addIndex(index.parts.filter { $0.isExpression != true }.map(\.text), of: table)
        }
        for (table, check) in try await checks(tables, condition, shape: shape) { rules[table]?.constraints.append(check) }
        // A table with a check, or a primary key, that is listed has all of
        // its checks, or that key, listed.
        func tablesWithout(_ kind: TableRules.Constraint.Kind) -> [TableRef] {
            tables.filter { table in
                guard let facts = rules[table.spelledOut], facts.viewText == nil, facts.unknown == nil else { return false }
                return !facts.constraints.contains { $0.kind == kind }
            }
        }
        let unchecked = tablesWithout(.check)
        let keyless = tablesWithout(.primaryKey)
        for table in try await tablesWithHiddenChecks(among: unchecked, shape: shape) {
            rules[table.spelledOut]?.leaveOpen(["checks"])
        }
        if shape.isMariaDB {
            let parts = ["indexes", "constraints", "foreign_keys"]
            let open = try await tablesWithHiddenIndexes(among: keyless, looks)
            for table in open.hidden + open.unasked { rules[table.spelledOut]?.leaveOpen(parts) }
            for table in open.unasked { rules[table.spelledOut]?.isBeyondLooks = true }
        } else {
            // The indexes are whole there, and a key over such a column is
            // left out or cut.
            for table in hidden.tables { rules[table]?.leaveOpen(["foreign_keys"]) }
        }
        // By a statement of its own. MariaDB opens a table to answer
        // CREATE_OPTIONS or a number such as TABLE_ROWS, and MySQL asks its
        // engine for the number; the error of a table that does not open then
        // stands in place of the comment
        // (https://dev.mysql.com/doc/refman/8.4/en/information-schema-tables-table.html).
        // For these columns no table is opened, so a damaged MyISAM table and
        // a MERGE table without its member keep their comment (observed on
        // MySQL 8.4.13 and MariaDB 11.8.10).
        for row in try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE, TABLE_COLLATION, TABLE_COMMENT
            FROM information_schema.TABLES WHERE \(condition)
            """
        ) {
            guard let table = Self.table(row) else { continue }
            rules[table]?.comment = Self.tableComment(row.text(4), type: row.text(2), collation: row.text(3))
        }
        // Also of a table that was dropped since the first statement.
        for (table, facts) in rules where facts.comment == nil {
            rules[table]?.unknown = (facts.unknown ?? []) + ["comment"]
        }
        var result: [TableRef: TableRules] = [:]
        for pair in resolved { result[pair.ref] = rules[pair.table.spelledOut] }
        return result
    }

    /// What PARTITION BY says of `tables`, without the partitions themselves
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-partitions-table.html).
    /// Only partitioned ones are asked for, since MariaDB opens each table for
    /// this (`partitions_fields_info` in its `sql/sql_show.cc`).
    private func partitioning(of tables: [TableRef]) async throws -> [(table: String, option: String)] {
        guard !tables.isEmpty else { return [] }
        let rows = try await connection.queryAll(
            """
            SELECT DISTINCT TABLE_SCHEMA, TABLE_NAME, PARTITION_METHOD, PARTITION_EXPRESSION, SUBPARTITION_METHOD, SUBPARTITION_EXPRESSION
            FROM information_schema.PARTITIONS
            WHERE \(Self.condition(tables, "TABLE_SCHEMA", "TABLE_NAME")) AND PARTITION_METHOD IS NOT NULL
            """
        )
        return rows.compactMap { row in
            guard let table = Self.table(row), let option = Self.partitioning(row.text(2), row.text(3), row.text(4), row.text(5)) else { return nil }
            return (table, option)
        }
    }

    /// Nil for the error that stands in place of a comment. MariaDB still
    /// reads the definition file of a table, and gives one that it cannot read
    /// the type BASE TABLE, also if it is a view, the error as the comment and
    /// no collation (`get_schema_tables_record` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc, observed
    /// on 11.8.10). A table that was read always has a collation.
    static func tableComment(_ text: String?, type: String?, collation: String?) -> String? {
        // CREATE VIEW takes no comment
        // (https://dev.mysql.com/doc/refman/8.4/en/create-view.html), and the
        // server has the word VIEW or an error in its place.
        if type?.hasSuffix("VIEW") == true { return "" }
        return collation == nil ? nil : text ?? ""
    }

    static func partitioning(_ method: String?, _ expression: String?, _ part: String?, _ partExpression: String?) -> String? {
        func words(_ method: String, _ expression: String?) -> String { method + (expression.map { " (\($0))" } ?? "") }
        guard let method else { return nil }
        return "PARTITION BY " + words(method, expression) + (part.map { " SUBPARTITION BY " + words($0, partExpression) } ?? "")
    }

    /// From SHOW CREATE TABLE: `information_schema` has the comment of an
    /// index and not its KEY_BLOCK_SIZE or ENGINE_ATTRIBUTE. Nil also where
    /// the mode of the session hides them, so that no index is made again
    /// without them.
    public func indexProperties(of table: TableRef) async throws -> [String: [String]]? {
        let object = SchemaObject(kind: .table, name: table.name, database: table.database ?? defaultDatabase)
        let shown = try await definition(of: object)
        guard shown.hiding.ofKeys.isEmpty else { return nil }
        return CreateTableText(shown.sql, quotesNames: true).map(Self.indexProperties)
    }

    public func columnDependents(of table: TableRef, columns: [String], rules: TableRules?) async throws -> [ColumnDependent]? {
        guard let rules, rules.hasEveryCheck else { return nil }
        let shape = try await catalogShape()
        let found = rules.dependents(of: columns, quotesNames: true)
        let namesLevel = shape.contains("CHECK_CONSTRAINTS.LEVEL")
        return Self.settled(found, of: columns, isMariaDB: shape.isMariaDB, namesLevel: namesLevel)
    }

    /// Whether a check goes with a column.
    ///
    /// MySQL drops the check of one column with it, and refuses the column of
    /// any other, also when a statement removes all its columns
    /// (https://dev.mysql.com/doc/refman/8.4/en/alter-table.html, and
    /// `prepare_check_constraints_for_alter` in `sql/sql_table.cc` of 8.0.16,
    /// the first version with checks, to 9.7).
    ///
    /// MariaDB drops the check that is written at a column with it, and one of
    /// the table with the last of its columns, which one statement can do
    /// (`mysql_prepare_alter_table` in `sql/sql_table.cc` from 10.2.8 on,
    /// https://jira.mariadb.org/browse/MDEV-11114). That depends on what else
    /// is removed, so `outcome` stays open there. Every version with
    /// CHECK_CONSTRAINTS is newer than 10.2.8.
    static func settled(
        _ dependents: [ColumnDependent], of tableColumns: [String], isMariaDB: Bool, namesLevel: Bool
    ) -> [ColumnDependent] {
        dependents.map { found in
            guard found.kind == .constraint, found.outcome == nil else { return found }
            var dependent = found
            guard let columns = found.columns else {
                dependent.outcome = .unsettled
                return dependent
            }
            if !isMariaDB {
                dependent.outcome = columns.count == 1 ? .removed : .refused
            } else if !namesLevel, tableColumns.contains(found.name), columns != [found.name] {
                // Without a level, the name is all there is: a check written
                // at a column has that of the column, and one of the table
                // can have it too.
                dependent.outcome = .unsettled
            }
            return dependent
        }
    }

    /// What follows the columns of each index, but for the usual USING BTREE.
    static func indexProperties(in table: CreateTableText) -> [String: [String]] {
        var properties: [String: [String]] = [:]
        for case .other(_, let keyword, let text) in table.items where ["KEY", "UNIQUE", "PRIMARY"].contains(keyword) {
            let tokens = CatalogToken.all(in: text, readsBackslashes: true)
            guard let open = tokens.firstIndex(where: { $0.text == "(" }) else { continue }
            var depth = 0
            let close = tokens[open...].firstIndex { token in
                if token.text == "(" { depth += 1 }
                if token.text == ")" { depth -= 1 }
                return depth == 0
            }
            var rest = tokens[((close ?? open) + 1)...]
            if rest.first?.isWord("USING") == true, rest.dropFirst().first?.isWord("BTREE") == true { rest = rest.dropFirst(2) }
            guard !rest.isEmpty else { continue }
            // MySQL writes `/*!80000 INVISIBLE */`.
            let words = rest.sourceText.replacingOccurrences(of: #"/\*!\d* ?| ?\*/"#, with: "", options: .regularExpression)
            properties[tokens[..<open].last { $0.kind == .quotedName }?.name ?? "PRIMARY"] = [words]
        }
        return properties
    }

    /// Those of `tables`, for which no check is listed, that can have one all
    /// the same. MySQL lists the checks of every table it lists. A right that
    /// comes from a role is not among those read here, and then more is said
    /// to be unknown than is.
    private func tablesWithHiddenChecks(among tables: [TableRef], shape: CatalogShape) async throws -> [TableRef] {
        guard !tables.isEmpty else { return [] }
        if shape.contains("CHECK_CONSTRAINTS.CHECK_CLAUSE") {
            guard shape.isMariaDB else { return [] }
            let rights = try await ownRights(version: "")
            return tables.filter { !rights.listsChecksAndIndexes(in: $0.database ?? "") }
        }
        let version = try await connection.queryAll("SELECT VERSION()").first?.text(0)
        return MySQLVersion(version).hasChecksWithoutAView ? tables : []
    }

    /// Those of `tables`, for which MariaDB lists no primary key, that can
    /// have one all the same: `hidden`, and `unasked` where `looks` ended.
    ///
    /// Without a right to the whole table STATISTICS leaves out every index
    /// over a column that the account may not read, without an error, and
    /// TABLE_PRIVILEGES does not tell of a right that comes from a role. SHOW
    /// CREATE TABLE is refused in just that case: it takes a right to the
    /// whole table too, wherever it was granted (`get_schema_stat_record` and
    /// `mysqld_show_create_get_fields` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc).
    ///
    /// One statement per table, and only for a table in a database for which
    /// the account has no right of its own.
    private func tablesWithHiddenIndexes(
        among tables: [TableRef], _ looks: TableLooks
    ) async throws -> (hidden: [TableRef], unasked: [TableRef]) {
        guard !tables.isEmpty else { return ([], []) }
        let rights = try await ownRights(version: "")
        let open = tables.filter { !rights.listsChecksAndIndexes(in: $0.database ?? "") }
        let asked = looks.take(open.count)
        var hidden: [TableRef] = []
        for table in open.prefix(asked) {
            do {
                let shown = try await definition(of: SchemaObject(kind: .table, name: table.name, database: table.database))
                if Self.canHavePrimaryKey(shown.sql) { hidden.append(table) }
            } catch DriverError.queryFailed(_, _, let fields) where fields?.isStop != true {
                // Refused, or the table cannot be opened, and then its
                // indexes are not listed either.
                hidden.append(table)
            }
        }
        return (hidden, Array(open.dropFirst(asked)))
    }

    /// True also for a text that is not understood.
    static func canHavePrimaryKey(_ sql: String) -> Bool {
        guard let table = CreateTableText(sql, quotesNames: true) else { return true }
        return table.items.contains { if case .other(_, "PRIMARY", _) = $0 { true } else { false } }
    }

    private static func table(_ row: [BerryValue]) -> String? {
        guard let schema = row.text(0), let name = row.text(1) else { return nil }
        return TableRef(database: schema, name: name).spelledOut
    }

    private struct CatalogShape {
        let columns: Set<String>
        func contains(_ column: String) -> Bool { columns.contains(column) }
        /// Only MariaDB keeps the table beside the name of a check, which is
        /// unique within a table there and within a database on MySQL
        /// (https://mariadb.com/kb/en/information-schema-check_constraints-table/).
        var isMariaDB: Bool { contains("CHECK_CONSTRAINTS.TABLE_NAME") }

        /// An expression as SHOW CREATE TABLE writes it. Only MySQL 8.0 and
        /// later escape it once more, and these alone have IS_VISIBLE: 5.7
        /// gives the text of its file
        /// (https://github.com/mysql/mysql-server/blob/mysql-5.7.44/sql/sql_show.cc),
        /// and so does MariaDB.
        func expression(_ text: String) -> String { contains("STATISTICS.IS_VISIBLE") ? MySQLIntrospector.unescapedExpression(text) : text }
    }

    /// Which of the columns that came with some version the server has.
    private func catalogShape() async throws -> CatalogShape {
        let rows = try await connection.queryAll(
            """
            SELECT TABLE_NAME, COLUMN_NAME FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = 'information_schema' AND TABLE_NAME IN ('COLUMNS', 'STATISTICS', 'CHECK_CONSTRAINTS', 'TABLE_CONSTRAINTS')
            """
        )
        return CatalogShape(columns: Set(rows.compactMap { row in
            row.text(0).flatMap { table in row.text(1).map { "\(table).\($0)".uppercased() } }
        }))
    }

    static func column(_ name: String, collation: String?, comment: String?, extra: String, expression: String?) -> TableRules.Column {
        var facts = TableRules.Column(name: name)
        facts.collation = collation
        facts.comment = comment.flatMap { $0.isEmpty ? nil : $0 }
        let words = extra.uppercased()
        if words.contains("AUTO_INCREMENT") { facts.identity = "AUTO_INCREMENT" }
        if words.contains("INVISIBLE") { facts.isInvisible = true }
        if let range = extra.range(of: "on update ", options: .caseInsensitive) {
            facts.onUpdate = String(extra[range.upperBound...].prefix { $0 != " " && $0 != "," })
        }
        // `DEFAULT_GENERATED` is a default that is an expression.
        if words.contains("VIRTUAL GENERATED") || words.contains("STORED GENERATED") {
            facts.generation = words.contains("STORED GENERATED") ? .stored : .virtual
            facts.expression = expression.flatMap { $0.isEmpty ? nil : $0 }
            if facts.expression == nil { facts.unknown = ["expression"] }
        }
        return facts
    }

    /// MySQL escapes the whole text of an expression once more for
    /// `information_schema`: a default, a generated column, a part of an index
    /// and a check. `concat(_utf8mb4\'a\')` is there what SHOW CREATE TABLE
    /// writes as `_utf8mb4'a'`, and `\\\\d` what it writes as `\\d`.
    /// `convert_and_print` in
    /// https://github.com/mysql/mysql-server/blob/mysql-8.4.3/sql/dd/dd_table.cc
    /// does it with `String::print` of
    /// https://github.com/mysql/mysql-server/blob/mysql-8.4.3/sql-common/sql_string.cc,
    /// whose six pairs are these.
    static func unescapedExpression(_ text: String) -> String {
        guard text.contains("\\") else { return text }
        let pairs: [Unicode.Scalar: Unicode.Scalar] = ["\\": "\\", "'": "'", "0": "\0", "n": "\n", "r": "\r", "Z": "\u{1A}"]
        var result = String.UnicodeScalarView()
        var isEscaped = false
        for scalar in text.unicodeScalars {
            if isEscaped {
                isEscaped = false
                if let plain = pairs[scalar] { result.append(plain) } else { result.append(contentsOf: ["\\", scalar]) }
            } else if scalar == "\\" {
                isEscaped = true
            } else {
                result.append(scalar)
            }
        }
        if isEscaped { result.append("\\") }
        return String(result)
    }

    private func indexes(_ condition: String, shape: CatalogShape) async throws -> [(table: String, index: TableRules.Index)] {
        let expression = shape.contains("STATISTICS.EXPRESSION") ? "EXPRESSION" : "NULL"
        let isUnused = shape.contains("STATISTICS.IS_VISIBLE") ? "IS_VISIBLE = 'NO'"
            : shape.contains("STATISTICS.IGNORED") ? "IGNORED = 'YES'" : "0"
        let rows = try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, INDEX_NAME, NON_UNIQUE, INDEX_TYPE, COLUMN_NAME, \(expression), COLLATION, SUB_PART, \(isUnused)
            FROM information_schema.STATISTICS WHERE \(condition) ORDER BY TABLE_SCHEMA, TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX
            """
        )
        var indexes: [(table: String, index: TableRules.Index)] = []
        for row in rows {
            guard let table = Self.table(row), let name = row.text(2) else { continue }
            if indexes.last?.table != table || indexes.last?.index.name != name {
                var index = TableRules.Index(name: name, method: row.text(4), isUnique: row.integer(3) == 0)
                index.isValid = row.integer(9) == 1 ? false : nil
                indexes.append((table, index))
            }
            var options: [String] = []
            if let length = row.integer(8) { options.append("(\(length))") }
            if row.text(7) == "D" { options.append("DESC") }
            let column = row.text(5)
            let text = column ?? row.text(6).map(shape.expression) ?? ""
            indexes[indexes.count - 1].index.parts.append(
                .init(text, isExpression: column == nil, options: options.isEmpty ? nil : options.joined(separator: " "))
            )
        }
        return indexes
    }

    /// A server before MySQL 8.0.16 reads a check and forgets it
    /// (https://dev.mysql.com/doc/refman/8.4/en/create-table-check-constraints.html).
    ///
    /// Two statements put together here: joined by the server, MySQL 8.4
    /// compared every check with every other, 6 s for 500 of 2,000 tables.
    ///
    /// MariaDB leaves the checks out of TABLE_CONSTRAINTS for an account that
    /// can only read, without an error. CHECK_CONSTRAINTS has them, beside
    /// their table, for an account that may read the whole database, so that
    /// view alone is asked there. It leaves out those of a table on which
    /// alone the account has rights, see
    /// `MySQLAccountRights.listsChecksAndIndexes`
    /// (`get_schema_constraints_record` and `get_check_constraints_record` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc).
    /// `condition` is that of `tables` on TABLE_SCHEMA and TABLE_NAME.
    private func checks(
        _ tables: [TableRef], _ condition: String, shape: CatalogShape
    ) async throws -> [(table: String, check: TableRules.Constraint)] {
        guard shape.contains("CHECK_CONSTRAINTS.CHECK_CLAUSE") else { return [] }
        if shape.isMariaDB { return try await checksOfMariaDB(tables, namesLevel: shape.contains("CHECK_CONSTRAINTS.LEVEL")) }
        let isEnforced = shape.contains("TABLE_CONSTRAINTS.ENFORCED") ? "ENFORCED" : "NULL"
        let rows = try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_NAME, \(isEnforced), CONSTRAINT_SCHEMA
            FROM information_schema.TABLE_CONSTRAINTS
            WHERE CONSTRAINT_TYPE = 'CHECK' AND \(condition)
            ORDER BY TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_NAME
            """
        )
        guard !rows.isEmpty else { return [] }
        let names = Set(rows.compactMap { $0.text(2) }).sorted().map { MySQLStringLiteral.render($0) }
        let schemas = Set(rows.compactMap { $0.text(4) }).sorted().map { MySQLStringLiteral.render($0) }
        var clauses: [[String?]: String] = [:]
        for row in try await connection.queryAll(
            """
            SELECT CONSTRAINT_SCHEMA, CONSTRAINT_NAME, CHECK_CLAUSE FROM information_schema.CHECK_CONSTRAINTS
            WHERE CONSTRAINT_SCHEMA IN (\(schemas.joined(separator: ", "))) AND CONSTRAINT_NAME IN (\(names.joined(separator: ", ")))
            """
        ) {
            clauses[[row.text(0), row.text(1)]] = row.text(2)
        }
        return rows.compactMap { row in
            guard let table = Self.table(row) else { return nil }
            let text = clauses[[row.text(4), row.text(2)]].map(shape.expression)
            var check = TableRules.Constraint(name: row.text(2), kind: .check, definition: text)
            check.isEnforced = row.text(3).map { $0.uppercased() == "YES" }
            check.unknown = text == nil ? ["definition"] : nil
            return (table, check)
        }
    }

    private func checksOfMariaDB(
        _ tables: [TableRef], namesLevel: Bool
    ) async throws -> [(table: String, check: TableRules.Constraint)] {
        // `Column` for a check written at a column, whose name it has.
        let level = namesLevel ? "`LEVEL`" : "NULL"
        let rows = try await connection.queryAll(
            """
            SELECT CONSTRAINT_SCHEMA, TABLE_NAME, CONSTRAINT_NAME, CHECK_CLAUSE, \(level) FROM information_schema.CHECK_CONSTRAINTS
            WHERE \(Self.condition(tables, "CONSTRAINT_SCHEMA", "TABLE_NAME"))
            ORDER BY CONSTRAINT_SCHEMA, TABLE_NAME, CONSTRAINT_NAME
            """
        )
        return rows.compactMap { row in
            guard let table = Self.table(row) else { return nil }
            var check = TableRules.Constraint(name: row.text(2), kind: .check, definition: row.text(3))
            if row.text(4)?.uppercased() == "COLUMN", let column = row.text(2) { check.columns = [column] }
            check.unknown = check.definition == nil ? ["definition"] : nil
            return (table, check)
        }
    }
}

extension MySQLIntrospector: ColumnDefinitionReading {
    public func columnDefinitions(of table: TableRef) async throws -> [ColumnDefinition] {
        let object = SchemaObject(kind: .table, name: table.name, database: table.database ?? defaultDatabase)
        let shown = try await definition(of: object)
        let isExplicit = try await connection.queryAll("SELECT @@SESSION.explicit_defaults_for_timestamp").first?.integer(0)
        return Self.columnDefinitions(
            in: shown.sql, mode: shown.laterMode, timestampsAreImplicit: isExplicit == 0, hiddenBy: shown.hiding.ofColumns.first
        )
    }

    /// SHOW CREATE TABLE doubles a backslash in a text also for a session that
    /// would then read it as two (observed with MariaDB 13.1), so such a
    /// column cannot be given back there. `mode` is the `sql_mode` in
    /// which a statement with the text will run, and `hiddenBy` the one that
    /// kept attributes out of the text.
    static func columnDefinitions(
        in sql: String, mode: String, timestampsAreImplicit: Bool, hiddenBy hidingMode: String? = nil
    ) -> [ColumnDefinition] {
        let modes = SQLModeMeaning.modes(in: mode)
        let readsBackslashes = !modes.contains("NO_BACKSLASH_ESCAPES")
        let replacesValues = modes.isDisjoint(with: ["STRICT_TRANS_TABLES", "STRICT_ALL_TABLES"])
        return (CreateTableText(sql, quotesNames: true)?.columns ?? []).map { column in
            var definition = ColumnDefinition(
                name: column.name, type: column.type, isNullable: column.isNullable, defaultValue: column.defaultValue
            )
            definition.text = column
            definition.timestampsAreImplicit = timestampsAreImplicit
            definition.replacesValues = replacesValues
            // Before the others, since these also stand in the way of a
            // statement that repeats the column with another comment.
            if let mode = hidingMode ?? SQLModeMeaning.changing(type: column.type, column.expressions, in: modes) {
                definition.obstacle = .attribute("sql_mode = \(mode)")
            } else if let option = column.clauses.first(where: Self.isUnknownOption) {
                definition.obstacle = .attribute(option.text)
            } else if column.has(.generated) {
                definition.obstacle = .generated
            } else if !readsBackslashes, column.definition.contains("\\") {
                definition.obstacle = .attribute("NO_BACKSLASH_ESCAPES")
            }
            return definition
        }
    }

    /// MariaDB shows an option that the engine does not know in a comment, and
    /// a statement with the comment takes it away (`append_create_options` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc). One that
    /// begins with `/*!` or `/*M!` is run.
    private static func isUnknownOption(_ clause: ColumnClauses.Clause) -> Bool {
        clause.text.hasPrefix("/*") && !clause.text.hasPrefix("/*!") && !clause.text.hasPrefix("/*M!")
    }
}

extension ColumnClauses {
    /// The clauses that hold SQL to work out, and not a word or a text.
    fileprivate var expressions: [String] {
        clauses.filter { [.defaultValue, .onUpdate, .generated, .other("CHECK")].contains($0.kind) }.map(\.value)
    }
}

extension MySQLIntrospector: CheckConditionReading {
    /// From SHOW CREATE TABLE as well. CHECK_CLAUSE of MySQL has other
    /// characters than the check where a text in it is not ASCII: `é` is
    /// `Ã©` there (observed with MySQL 8.4.13).
    public func checkConditions(of table: TableRef) async throws -> [TableCheck] {
        let object = SchemaObject(kind: .table, name: table.name, database: table.database ?? defaultDatabase)
        let shown = try await definition(of: object).sql
        return CreateTableText(shown, quotesNames: true).map { Self.checks(in: $0) } ?? []
    }
}

extension MySQLIntrospector: TableCheckReading {
    public var hasUniqueConstraints: Bool { false }

    /// From SHOW CREATE TABLE, which needs no more than the right to read the
    /// table. MariaDB leaves the checks out of TABLE_CONSTRAINTS for an account
    /// that can only read, without an error (`get_schema_constraints_record`
    /// in https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc). The
    /// text also tells a check of the table from one that is a part of a
    /// column.
    public func checks(of table: TableRef, in rules: TableRules) async throws -> [TableCheck]? {
        let object = SchemaObject(kind: .table, name: table.name, database: table.database ?? defaultDatabase)
        let shown = try await definition(of: object)
        let modes = SQLModeMeaning.modes(in: shown.laterMode)
        return CreateTableText(shown.sql, quotesNames: true).map { Self.checks(in: $0, writtenIn: modes) }
    }

    /// With the reason at those that a statement in `modes` would change.
    static func checks(in table: CreateTableText, writtenIn modes: Set<String>) -> [TableCheck] {
        checks(in: table).map { check in
            var check = check
            check.obstacle = SQLModeMeaning.changing([check.condition].compactMap { $0 }, in: modes).map { "sql_mode = \($0)" }
            return check
        }
    }

    static func checks(in table: CreateTableText) -> [TableCheck] {
        table.items.flatMap { item -> [TableCheck] in
            switch item {
            case .column(let column):
                return column.clauses.filter { $0.kind == .other("CHECK") }.map { clause in
                    TableCheck(name: nil, clause: clause.text, ownColumn: column.name, readsBackslashes: true)
                        ?? TableCheck(name: nil, condition: nil, ownColumn: column.name)
                }
            case .other(let name, "CHECK", let text):
                guard var check = TableCheck(name: name, clause: text, readsBackslashes: true) else {
                    return [TableCheck(name: name, condition: nil)]
                }
                // MySQL writes `/*!80016 NOT ENFORCED */`.
                check.extras = check.extras.map {
                    $0.replacingOccurrences(of: #"/\*!\d* ?| ?\*/"#, with: "", options: .regularExpression)
                }
                return [check]
            case .other: return []
            }
        }
    }
}
