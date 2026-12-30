import BerryDriverKit
import Foundation

/// Introspection via information_schema + SHOW CREATE TABLE
/// In MySQL, database and schema are the same thing.
public struct MySQLIntrospector: TableTriggerReading {
    let connection: MySQLDriverConnection
    /// Read when a call names none; nil reads the current database.
    var defaultDatabase: String?
    private let dialect = MySQLDialect()

    private static let systemSchemas = ["mysql", "information_schema", "performance_schema", "sys"]

    public func databases() async throws -> [DatabaseInfo] {
        let rows = try await connection.queryAll("SHOW DATABASES")
        return rows.compactMap { row in
            guard let name = row.text(0) else { return nil }
            return DatabaseInfo(name: name, isSystem: Self.systemSchemas.contains(name.lowercased()))
        }
    }

    public func objects(in database: String?) async throws -> [SchemaObject] {
        let schemaFilter = (database ?? defaultDatabase).map { "= \(MySQLStringLiteral.render($0))" } ?? "= DATABASE()"
        let tableRows = try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE
            FROM information_schema.TABLES
            WHERE TABLE_SCHEMA \(schemaFilter)
            ORDER BY TABLE_TYPE, TABLE_NAME
            """
        ).requiring(columns: 3)
        var result: [SchemaObject] = tableRows.compactMap { row in
            guard case .text(let schema) = row[0],
                  case .text(let name) = row[1],
                  case .text(let type) = row[2] else { return nil }
            let kind: SchemaObjectKind = type.contains("VIEW") ? .view : .table
            return SchemaObject(kind: kind, name: name, database: schema)
        }

 // Functions & procedures. MySQL forbids overloading, so the
        // name is a unique key within its schema.
        let routineRows = try await connection.queryAll(
            """
            SELECT ROUTINE_SCHEMA, ROUTINE_NAME, ROUTINE_TYPE
            FROM information_schema.ROUTINES
            WHERE ROUTINE_SCHEMA \(schemaFilter)
            ORDER BY ROUTINE_TYPE, ROUTINE_NAME
            """
        ).requiring(columns: 3)
        result += routineRows.compactMap { row in
            guard case .text(let schema) = row[0],
                  case .text(let name) = row[1],
                  case .text(let type) = row[2] else { return nil }
            return SchemaObject(kind: type == "PROCEDURE" ? .procedure : .function, name: name, database: schema)
        }

 // Triggers.
        let triggerRows = try await connection.queryAll(
            """
            SELECT TRIGGER_SCHEMA, TRIGGER_NAME
            FROM information_schema.TRIGGERS
            WHERE TRIGGER_SCHEMA \(schemaFilter)
            ORDER BY TRIGGER_NAME
            """
        ).requiring(columns: 2)
        result += triggerRows.compactMap { row in
            guard case .text(let schema) = row[0], case .text(let name) = row[1] else { return nil }
            return SchemaObject(kind: .trigger, name: name, database: schema)
        }

        return result
    }

    /// The server lists a trigger only to an account that may create one
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-triggers-table.html).
    public func triggers(of table: TableRef) async throws -> [TableTrigger] {
        let schema = (table.database ?? defaultDatabase).map { MySQLStringLiteral.render($0) } ?? "DATABASE()"
        return TableTrigger.reading(try await connection.queryAll(
            """
            SELECT TRIGGER_NAME, CAST(EVENT_MANIPULATION AS CHAR)
            FROM information_schema.TRIGGERS
            WHERE EVENT_OBJECT_SCHEMA = \(schema) AND EVENT_OBJECT_TABLE = \(MySQLStringLiteral.render(table.name))
            """
        ))
    }

    /// A rollback leaves the rows of MyISAM, MEMORY and Aria as they are
    /// (https://dev.mysql.com/doc/refman/8.4/en/nontransactional-tables.html).
    ///
    /// Triggers are listed to an account with the TRIGGER privilege on their
    /// table, and foreign keys to one with any privilege on theirs, which can
    /// lie in every database. So only TRIGGER on all of them shows everything
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-user-privileges-table.html).
    /// A right that comes from a role is not in this view, and then more is
    /// said to be hidden than is.
    ///
    /// `EXTRA` says which columns have `ON UPDATE CURRENT_TIMESTAMP`
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-columns-table.html).
    public func rowLimits(of table: TableRef, followedBy others: [TableRef]) async throws -> RowLimits {
        var limits = RowLimits()
        limits.followsRollback = try await tableStats(table).engineSupportsTransactions == true
        let rights = try await connection.queryAll(
            """
            SELECT COUNT(*) FROM information_schema.USER_PRIVILEGES
            WHERE PRIVILEGE_TYPE = 'TRIGGER' AND REPLACE(GRANTEE, '''', '') = CURRENT_USER()
            """
        )
        limits.mayOmitEffects = (rights.first?.integer(0) ?? 0) == 0
        let schema = (table.database ?? defaultDatabase).map { MySQLStringLiteral.render($0) } ?? "DATABASE()"
        let moving = try await connection.queryAll(
            """
            SELECT COLUMN_NAME FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = \(schema) AND TABLE_NAME = \(MySQLStringLiteral.render(table.name))
              AND LOWER(EXTRA) LIKE '%on update current_timestamp%'
            ORDER BY ORDINAL_POSITION
            """
        )
        limits.columnsSetOnUpdate = moving.compactMap { $0.text(0) }
        return limits
    }

    public func tableDetail(_ ref: TableRef) async throws -> TableDetail {
        let schemaExpr = (ref.database ?? defaultDatabase).map { MySQLStringLiteral.render($0) } ?? "DATABASE()"
        let table = MySQLStringLiteral.render(ref.name)

        let columnRows = try await connection.queryAll(
            """
            SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, COLUMN_KEY, EXTRA, VERSION()
            FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = \(schemaExpr) AND TABLE_NAME = \(table)
            ORDER BY ORDINAL_POSITION
            """
        ).requiring(columns: 7)
        let columns: [ColumnInfo] = columnRows.compactMap { row in
            guard case .text(let name) = row[0] else { return nil }
            let type = row[1].displayString ?? ""
            let nullable = row[2].displayString == "YES"
            let defaultValue = row[3].isNull ? nil : row[3].displayString
            let pk = row[4].displayString == "PRI"
            return ColumnInfo(
                name: name, declaredType: type, isNullable: nullable,
                defaultValue: defaultValue, isPrimaryKey: pk,
                exactDefault: Self.exactDefault(defaultValue, type: type, extra: row[5].displayString, version: row[6].displayString)
            )
        }

        let indexRows = try await connection.queryAll(
            """
            SELECT INDEX_NAME, NON_UNIQUE, GROUP_CONCAT(COLUMN_NAME ORDER BY SEQ_IN_INDEX)
            FROM information_schema.STATISTICS
            WHERE TABLE_SCHEMA = \(schemaExpr) AND TABLE_NAME = \(table)
            GROUP BY INDEX_NAME, NON_UNIQUE
            ORDER BY INDEX_NAME
            """
        ).requiring(columns: 3)
        let indexes: [IndexInfo] = indexRows.compactMap { row in
            guard case .text(let name) = row[0] else { return nil }
            let nonUnique: Bool = if case .int(let n) = row[1] { n != 0 } else { true }
            let cols = (row[2].displayString ?? "").split(separator: ",").map(String.init)
            return IndexInfo(name: name, isUnique: !nonUnique, columns: cols)
        }

        // An outer join: MariaDB lists the keys of a table to a user who may
        // only read it and leaves them out of REFERENTIAL_CONSTRAINTS, so
        // their actions are then not known. The table is part of the
        // condition because MariaDB 13.1 names constraints per table. Both
        // verified against MariaDB 11.8 and 13.1.
        let fkRows = try await connection.queryAll(
            """
            SELECT k.COLUMN_NAME, k.REFERENCED_TABLE_SCHEMA, k.REFERENCED_TABLE_NAME, k.REFERENCED_COLUMN_NAME,
                   r.DELETE_RULE, r.UPDATE_RULE
            FROM information_schema.KEY_COLUMN_USAGE k
            LEFT JOIN information_schema.REFERENTIAL_CONSTRAINTS r
              ON r.CONSTRAINT_SCHEMA = \(schemaExpr) AND r.TABLE_NAME = \(table) AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME
            WHERE k.TABLE_SCHEMA = \(schemaExpr) AND k.TABLE_NAME = \(table)
              AND k.REFERENCED_TABLE_NAME IS NOT NULL
            """
        ).requiring(columns: 6)
        let foreignKeys: [ForeignKeyInfo] = fkRows.compactMap { row in
            guard case .text(let column) = row[0],
                  case .text(let refSchema) = row[1],
                  case .text(let refTable) = row[2],
                  case .text(let refColumn) = row[3] else { return nil }
            return ForeignKeyInfo(
                column: column,
                referencedSchema: refSchema,
                referencedTable: refTable,
                referencedColumn: refColumn,
                onDelete: row[4].displayString.flatMap(ForeignKeyAction.init(rawValue:)),
                onUpdate: row[5].displayString.flatMap(ForeignKeyAction.init(rawValue:))
            )
        }

        return TableDetail(ref: ref, columns: columns, indexes: indexes, foreignKeys: foreignKeys)
    }

 /// `information_schema.TABLES` carries all four fields at once
    /// `TABLE_ROWS` is InnoDB's estimate (not exact; MySQL's own docs say so),
    /// `DATA_LENGTH + INDEX_LENGTH` is on-disk size, `ENGINE` and
    /// `TABLE_COMMENT` are exact. `ENGINES.TRANSACTIONS` is `YES` or `NO`
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-engines-table.html).
    ///
    /// The view does not say how old the estimate is: `UPDATE_TIME` is the
    /// last change of a row. MyISAM stores the exact count. From version 8.0
    /// MySQL itself keeps what the engine said for a day, unless it is set
    /// otherwise or ANALYZE TABLE runs
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-tables-table.html,
    /// https://mariadb.com/docs/server/reference/system-tables/information-schema/information-schema-tables/information-schema-tables-table).
    /// InnoDB writes a time into `mysql.innodb_table_stats`
    /// (https://dev.mysql.com/doc/refman/8.4/en/innodb-persistent-stats.html),
    /// which is not read: an account without access to it would be refused the
    /// whole query.
    public func tableStats(_ ref: TableRef) async throws -> TableStats {
        let schemaExpr = (ref.database ?? defaultDatabase).map { MySQLStringLiteral.render($0) } ?? "DATABASE()"
        let table = MySQLStringLiteral.render(ref.name)
        let rows = try await connection.queryAll(
            """
            SELECT T.TABLE_ROWS, T.DATA_LENGTH + T.INDEX_LENGTH, T.ENGINE, NULLIF(T.TABLE_COMMENT, ''),
                (SELECT E.TRANSACTIONS FROM information_schema.ENGINES E WHERE E.ENGINE = T.ENGINE), VERSION(),
                T.TABLE_TYPE, T.MAX_DATA_LENGTH
            FROM information_schema.TABLES T
            WHERE T.TABLE_SCHEMA = \(schemaExpr) AND T.TABLE_NAME = \(table)
            """
        ).requiring(columns: 8)
        guard let row = rows.first else {
            return TableStats(estimatedRowCount: nil, sizeBytes: nil, engine: nil, comment: nil)
        }
        return Self.tableStats(from: row)
    }

    /// Reads a row of `tableStats(_:)`.
    ///
    /// Of a table that it cannot open the server gives the error as the
    /// comment
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-tables-table.html),
    /// here of this one table alone.
    static func tableStats(from row: [BerryValue]) -> TableStats {
        let rowCount: Int64? = if case .int(let n) = row[0] { n } else { nil }
        let size: Int64? = if case .int(let n) = row[1] { n } else { nil }
        let engine: String? = if case .text(let e) = row[2] { e } else { nil }
        let comment: String? = if case .text(let c) = row[3] { c } else { nil }
        let supportsTransactions: Bool? = if case .text(let answer) = row[4] { answer.uppercased() == "YES" } else { nil }
        let version = MySQLVersion(row[5].displayString)
        let isView = row[6].displayString?.hasSuffix("VIEW") == true
        let largest: Int64? = if case .int(let n) = row[7] { n } else { nil }
        if !isView, version.isUnopenedTable(engine: engine, rows: rowCount, largestSize: largest) {
            return TableStats(
                estimatedRowCount: nil, sizeBytes: nil, engine: engine, engineSupportsTransactions: supportsTransactions, comment: nil,
                rowEvidence: Evidence(count: .notCounted, reason: comment.map(Evidence.Reason.failed) ?? .notGiven)
            )
        }
        return TableStats(
            estimatedRowCount: rowCount, sizeBytes: size, engine: engine,
            engineSupportsTransactions: supportsTransactions, comment: comment,
            rowEvidence: rowEvidence(engine: engine, version: version)
        )
    }

    /// ANALYZE TABLE is named for engines that it works with
    /// (https://dev.mysql.com/doc/refman/8.4/en/analyze-table.html), and for
    /// MyISAM only where the server keeps an earlier count.
    static func rowEvidence(engine: String?, version: MySQLVersion) -> Evidence {
        let isKept = version.major >= 8 && !version.isMariaDB && !version.isOther
        let isMyISAM = engine == "MyISAM"
        return Evidence(
            count: .estimate, source: isMyISAM ? .tableCount : .statistics(.notGiven), isKeptForADay: isKept,
            refreshCommand: engine == "InnoDB" || (isMyISAM && isKept) ? "ANALYZE TABLE" : nil
        )
    }

    /// Behind a comment that says so where the mode of the session hides a
    /// part of it. Only for reading: what takes the text apart asks
    /// `definition(of:)`.
    public func ddl(of object: SchemaObject) async throws -> String {
        let shown = try await definition(of: object)
        return shown.hiding.marking(shown.sql, object.kind)
    }

    /// What SHOW CREATE says of an object.
    struct ShownDefinition {
        let sql: String
        /// The `sql_mode` a routine or a trigger was made in.
        let ownMode: String?
        let hiding: HidingModes
        /// The `sql_mode` in which a statement made of it will run.
        let laterMode: String
    }

    /// The only reader of SHOW CREATE. `kind` is for a sequence, which is
    /// listed as a table.
    func definition(of object: SchemaObject, as kind: String? = nil) async throws -> ShownDefinition {
        guard let shown = try await shownDefinition(of: object, as: kind) else {
            throw DriverError.queryFailed(message: "Cannot fetch DDL of \(object.name)", code: nil)
        }
        return shown
    }

    /// Nil where the server answers without the text, as it does for a
    /// routine that the account may run and not read
    /// (https://dev.mysql.com/doc/refman/8.4/en/show-create-procedure.html).
    func shownDefinition(of object: SchemaObject, as kind: String? = nil) async throws -> ShownDefinition? {
        let qualified = object.database.map {
            "\(dialect.quoteIdentifier($0)).\(dialect.quoteIdentifier(object.name))"
        } ?? dialect.quoteIdentifier(object.name)

        // The DDL column differs per statement: TABLE/VIEW put it at index 1,
        // while FUNCTION/PROCEDURE/TRIGGER add a sql_mode column first (index 2).
        let (shown, ddlColumn): (String, Int) = switch object.kind {
        case .view: ("VIEW", 1)
        case .function: ("FUNCTION", 2)
        case .procedure: ("PROCEDURE", 2)
        case .trigger: ("TRIGGER", 2)
        default: ("TABLE", 1)
        }
        let (row, hiding, laterMode) = try await connection.showCreate("SHOW CREATE \(kind ?? shown) \(qualified)")
        guard let row, row.count > ddlColumn, case .text(let ddl) = row[ddlColumn] else { return nil }
        return ShownDefinition(sql: ddl, ownMode: ddlColumn == 2 ? row.text(1) : nil, hiding: hiding, laterMode: laterMode)
    }

    // MARK: - Bulk introspection

    public var bulkIntrospection: Bool { true }

    /// Always nil, so the caller lists the catalog on every check. The
    /// candidate is `information_schema.TABLES.CREATE_TIME`, which moves when
    /// ALTER TABLE rewrites a table's definition, `INSTANT` and `INPLACE`
    /// alters included, but it is a TIMESTAMP with one-second resolution and a
    /// replaced view keeps its own
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-tables-table.html).
    /// Measured against MySQL 8.4 (mysql:8.4, 8.4.11): in six of six runs a
    /// CREATE TABLE, an `INSTANT` ADD COLUMN and an `INPLACE` ADD INDEX issued
    /// one after another left the value equal, and CREATE OR REPLACE VIEW with
    /// a new column list left the view's value as it was. `UPDATE_TIME` follows
    /// row changes, not definitions, and read NULL after an INSERT in the same
    /// measurement. A token that missed an ALTER typed into a connected SQL
    /// editor would report the catalog as unchanged until some later change.
    public func schemaVersionToken(scope: SchemaScope) async throws -> String? { nil }

    /// The fingerprint hashes, per table or view, each column's position,
    /// name, type, nullability, default and key flag, in column order, and each
    /// index's name, uniqueness and key columns, so a changed default or a
    /// renamed index changes it. A default is hashed with a leading marker,
    /// which keeps a column without one apart from a column whose default is
    /// the empty string, as the details do. A functional key part has no column name and
    /// counts with an empty one, since `GROUP_CONCAT` would otherwise drop the
    /// whole element and an expression-only index would leave no trace. Row
    /// counts, cardinality and auto-increment values are left out: they change
    /// with data and with `ANALYZE TABLE`, and a fingerprint that followed them
    /// would send every table to a full re-read after any write. It does not
    /// see a replaced view body that keeps the same columns.
    ///
    /// `GROUP_CONCAT` cuts its result at `group_concat_max_len`, 1024
    /// characters by default on MySQL, which a table with a few dozen columns
    /// exceeds; the fingerprint would then ignore every later column
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_group_concat_max_len).
    /// The limit is raised for this query alone where the server can, so the
    /// user's session keeps its own limit and a server session a pooler hands
    /// to another client carries nothing; an older server raises it for the
    /// session.
    ///
    /// `SHA2` and not `MD5`, which MySQL 9.7.4 answers as a function that does
    /// not exist. A fingerprint only has to tell two definitions apart, so its
    /// first half is enough.
    ///
    /// MariaDB reports a system-versioned table as `SYSTEM VERSIONED`
    /// (https://mariadb.com/kb/en/information-schema-tables-table/); it has
    /// columns, indexes and keys like any table and is listed as one, verified
    /// against MariaDB 11.8.9. A sequence, `SEQUENCE` there, is left out: it is
    /// a generator with no columns or keys of its own to harvest.
    public func objectSummaries(scope: SchemaScope) async throws -> [SchemaObjectSummary] {
        let rows = try await connection.queryAll(
            """
            SELECT t.TABLE_SCHEMA, t.TABLE_NAME, t.TABLE_TYPE,
                   LEFT(SHA2(CONCAT(
                     COALESCE((SELECT GROUP_CONCAT(CONCAT(c.ORDINAL_POSITION, ':', c.COLUMN_NAME, ':', c.COLUMN_TYPE, ':',
                                                          c.IS_NULLABLE, ':', COALESCE(CONCAT('=', c.COLUMN_DEFAULT), ''), ':', c.COLUMN_KEY)
                                                   ORDER BY c.ORDINAL_POSITION SEPARATOR ',')
                                 FROM information_schema.COLUMNS c
                                WHERE c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME), ''),
                     '|',
                     COALESCE((SELECT GROUP_CONCAT(CONCAT(s.INDEX_NAME, ':', s.NON_UNIQUE, ':', s.SEQ_IN_INDEX, ':', COALESCE(s.COLUMN_NAME, ''))
                                                   ORDER BY s.INDEX_NAME, s.SEQ_IN_INDEX SEPARATOR ',')
                                 FROM information_schema.STATISTICS s
                                WHERE s.TABLE_SCHEMA = t.TABLE_SCHEMA AND s.TABLE_NAME = t.TABLE_NAME), '')
                   ), 256), 32) AS fingerprint
            FROM information_schema.TABLES t
            WHERE \(try await scopeFilter(scope, schemaColumn: "t.TABLE_SCHEMA")) AND t.TABLE_TYPE IN ('BASE TABLE', 'SYSTEM VERSIONED', 'VIEW')
            ORDER BY t.TABLE_SCHEMA, t.TABLE_NAME
            """,
            groupConcatMaxLength: 1_048_576
        ).requiring(columns: 4)
        return rows.compactMap { row in
            guard case .text(let schema) = row[0],
                  case .text(let name) = row[1],
                  case .text(let type) = row[2] else { return nil }
            let fingerprint: String? = if case .text(let value) = row[3] { value } else { nil }
            return SchemaObjectSummary(
                ref: TableRef(database: schema, name: name),
                kind: type == "VIEW" ? .view : .table,
                fingerprint: fingerprint
            )
        }
    }

    /// One element per column pair, in key order, for keys whose own table is
    /// in scope; the referenced table may lie in any schema. A key of which a
    /// column is hidden is left out: its pairs would make a shorter one.
    public func foreignKeys(scope: SchemaScope) async throws -> [ForeignKeyRelation] {
        let filter = try await scopeFilter(scope, schemaColumn: "TABLE_SCHEMA")
        let rows = try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME,
                   REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME, CONSTRAINT_NAME
            FROM information_schema.KEY_COLUMN_USAGE
            WHERE REFERENCED_TABLE_NAME IS NOT NULL AND \(filter)
            ORDER BY TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_NAME, ORDINAL_POSITION
            """
        ).requiring(columns: 7)
        let relations = rows.compactMap { row -> ForeignKeyRelation? in
            guard case .text(let sourceSchema) = row[0],
                  case .text(let sourceTable) = row[1],
                  case .text(let column) = row[2],
                  case .text(let targetSchema) = row[3],
                  case .text(let targetTable) = row[4],
                  case .text(let referencedColumn) = row[5] else { return nil }
            let constraintName: String? = if case .text(let name) = row[6] { name } else { nil }
            return ForeignKeyRelation(
                source: TableRef(database: sourceSchema, name: sourceTable),
                column: column,
                target: TableRef(database: targetSchema, name: targetTable),
                referencedColumn: referencedColumn,
                constraintName: constraintName
            )
        }
        let schemas = Array(Set(relations.compactMap(\.source.database)))
        guard let hidden = try await hiddenColumns(where: filter, in: schemas) else { return relations }
        // A name is unique within its table.
        let keys = Dictionary(grouping: relations) { [$0.source.spelledOut, ($0.constraintName ?? "").spelledOut] }
        let cut = Set(keys.filter { hidden.canCut($0.value.map(\.column), of: $0.key[0]) }.keys)
        return relations.filter { !cut.contains([$0.source.spelledOut, ($0.constraintName ?? "").spelledOut]) }
    }

    /// Nil where the server lists every key whole: for an account that may
    /// read all of `schemas`, and on MariaDB, which leaves out a key with a
    /// hidden column. `condition` is one on TABLE_SCHEMA and TABLE_NAME.
    ///
    /// Two statements put together here, for the reason given at `checks`.
    private func hiddenColumns(where condition: String, in schemas: [String]) async throws -> MySQLHiddenColumns? {
        guard !schemas.isEmpty else { return nil }
        let version = try await connection.queryAll("SELECT VERSION()").first?.text(0) ?? ""
        guard !MySQLVersion(version).isMariaDB else { return nil }
        guard try await !rightsWithExceptions(version: version).seeEverything(in: schemas) else { return nil }
        var hidden = MySQLHiddenColumns()
        var index: (id: [String], table: String, columns: [String])?
        for row in try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, INDEX_NAME, COLUMN_NAME FROM information_schema.STATISTICS
            WHERE \(condition) AND COLUMN_NAME IS NOT NULL ORDER BY TABLE_SCHEMA, TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX
            """
        ) {
            guard let schema = row.text(0), let table = row.text(1), let name = row.text(2), let column = row.text(3) else { continue }
            let id = [schema, table, name].map(\.spelledOut)
            if index?.id == id {
                index?.columns.append(column)
            } else {
                if let index { hidden.addIndex(index.columns, of: index.table) }
                index = (id, TableRef(database: schema, name: table).spelledOut, [column])
            }
        }
        if let index { hidden.addIndex(index.columns, of: index.table) }
        for row in try await connection.queryAll(
            "SELECT TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME FROM information_schema.COLUMNS WHERE \(condition)"
        ) {
            guard let schema = row.text(0), let table = row.text(1), let column = row.text(2) else { continue }
            hidden.list(column, of: TableRef(database: schema, name: table).spelledOut)
        }
        return hidden
    }

    /// Read from the text of each view, which both servers have. It is empty
    /// for an account without the `SHOW VIEW` privilege on the view, whose
    /// sources are then not known.
    public func viewSources(scope: SchemaScope) async throws -> [ViewSources] {
        let rows = try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, VIEW_DEFINITION FROM information_schema.VIEWS
            WHERE \(try await scopeFilter(scope, schemaColumn: "TABLE_SCHEMA"))
            """
        ).requiring(columns: 3)
        return rows.compactMap { row in
            guard case .text(let schema) = row[0], case .text(let name) = row[1], case .text(let text) = row[2],
                  let sources = MySQLViewText.sources(of: text) else { return nil }
            return ViewSources(view: TableRef(database: schema, name: name), sources: sources)
        }
    }

    // MARK: - Whole keys

    /// Two statements, one for the columns of the keys and one for their
    /// actions, put together by `MySQLForeignKeys`. Joined by the server,
    /// MariaDB would compare every row of one view with every row of the
    /// other, since neither has an index.
    ///
    /// Keys that point at a table are looked for in every database. MariaDB
    /// has no data dictionary and opens the tables to answer, as MySQL 5.7 did
    /// (https://dev.mysql.com/doc/refman/5.7/en/information-schema-optimization.html);
    /// 5,000 tables took about 0.1 s on MariaDB 11.8 and 13.1, and about 15 ms
    /// on MySQL 26.10, which reads its data dictionary.
    ///
    /// The actions are asked for by the tables the keys belong to and not by
    /// their parents: MariaDB opens only those tables then, and it leaves the
    /// parent's name out of `REFERENTIAL_CONSTRAINTS` for an account that has
    /// no privilege on the parent.
    ///
    /// The server shows a key to an account that has a privilege on the
    /// table the key belongs to
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-introduction.html#information-schema-privileges).
    /// A key pointing at a table the account may read, from one it may not,
    /// is missing from the answer without a sign that it is. With privileges
    /// on single columns MySQL lists only those columns of a key, which is
    /// then not `isWhole`, and MariaDB lists no key.
    public func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
        let columnCondition: String
        var tables: [TableRef] = []
        switch reach {
        case .touching(let refs):
            tables = try await resolved(refs)
            guard !tables.isEmpty else { return [] }
            columnCondition = """
                (\(Self.condition(tables, "TABLE_SCHEMA", "TABLE_NAME")) \
                OR \(Self.condition(tables, "REFERENCED_TABLE_SCHEMA", "REFERENCED_TABLE_NAME", alsoInLowerCase: true)))
                """
        case .from(let refs):
            tables = try await resolved(refs)
            guard !tables.isEmpty else { return [] }
            columnCondition = Self.condition(tables, "TABLE_SCHEMA", "TABLE_NAME")
        case .inScope(let scope):
            columnCondition = try await scopeFilter(scope, schemaColumn: "TABLE_SCHEMA")
        }
        var keys = MySQLForeignKeys(
            columns: try await connection.queryAll(
                """
                SELECT TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_NAME, COLUMN_NAME,
                       REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME, @@lower_case_table_names
                FROM information_schema.KEY_COLUMN_USAGE
                WHERE REFERENCED_TABLE_NAME IS NOT NULL AND \(columnCondition)
                ORDER BY TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_NAME, ORDINAL_POSITION
                """
            )
        )
        let actionCondition: String
        switch reach {
        case .touching:
            keys.keep(touching: tables)
            actionCondition = Self.condition(keys.sources, "CONSTRAINT_SCHEMA", "TABLE_NAME")
        case .from:
            keys.keep(from: tables)
            actionCondition = Self.condition(keys.sources, "CONSTRAINT_SCHEMA", "TABLE_NAME")
        case .inScope(let scope):
            actionCondition = try await scopeFilter(scope, schemaColumn: "CONSTRAINT_SCHEMA")
        }
        guard !keys.isEmpty else { return [] }
        let sources: String = switch reach {
        case .touching, .from: Self.condition(keys.sources, "TABLE_SCHEMA", "TABLE_NAME")
        case .inScope: columnCondition
        }
        if let hidden = try await hiddenColumns(where: sources, in: Array(Set(keys.sources.compactMap(\.database)))) {
            keys.markCut(by: hidden)
        }
        keys.addActions(try await connection.queryAll(
            """
            SELECT CONSTRAINT_SCHEMA, TABLE_NAME, CONSTRAINT_NAME, DELETE_RULE, UPDATE_RULE
            FROM information_schema.REFERENTIAL_CONSTRAINTS
            WHERE \(actionCondition)
            """
        ))
        if keys.mayMisspellParents {
            // Asked for a name, MariaDB answers with the spelling it was asked
            // with. LOWER keeps it from looking the database up by name.
            let schemas = Set(keys.parents.map { ($0.database ?? "").lowercased() }).sorted()
            keys.respellParents(as: try await connection.queryAll(
                """
                SELECT TABLE_SCHEMA, TABLE_NAME FROM information_schema.TABLES
                WHERE LOWER(TABLE_SCHEMA) IN (\(schemas.map { MySQLStringLiteral.render($0) }.joined(separator: ", ")))
                """
            ))
        }
        return keys.constraints
    }

    /// The tables `objectSummaries` lists, without a fingerprint.
    public func tableRefs(in scope: SchemaScope) async throws -> [TableRef] {
        let rows = try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME FROM information_schema.TABLES
            WHERE \(try await scopeFilter(scope, schemaColumn: "TABLE_SCHEMA")) AND TABLE_TYPE IN ('BASE TABLE', 'SYSTEM VERSIONED')
            ORDER BY TABLE_SCHEMA, TABLE_NAME
            """
        )
        return rows.compactMap { row in
            row.text(0).flatMap { schema in row.text(1).map { TableRef(database: schema, name: $0) } }
        }
    }

    /// `refs` with the connection's database where they name none.
    private func resolved(_ refs: [TableRef]) async throws -> [TableRef] {
        try await resolvedPairs(refs).map(\.table)
    }

    func resolvedPairs(_ refs: [TableRef]) async throws -> [(ref: TableRef, table: TableRef)] {
        var current = defaultDatabase
        if current == nil, refs.contains(where: { $0.database == nil }) {
            current = try await connection.queryAll("SELECT DATABASE()").first?.text(0)
        }
        return refs.compactMap { ref in (ref.database ?? current).map { (ref, TableRef(database: $0, name: ref.name)) } }
    }

    /// The default of a MySQL column as SQL. `EXTRA` says which one is an
    /// expression, and the server gives a text without its quotes
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-columns-table.html).
    /// Nil for no default and on MariaDB, which gives SQL.
    ///
    /// Before 8.0 `CURRENT_TIMESTAMP` of a date is not marked. It stays as it
    /// is, or it would differ from the same default on a newer server.
    static func exactDefault(_ value: String?, type: String, extra: String?, version: String?) -> String? {
        guard let value, !MySQLVersion(version).isMariaDB else { return nil }
        let kind = type.lowercased()
        let isDate = kind.hasPrefix("datetime") || kind.hasPrefix("timestamp")
        if isDate, value.uppercased().hasPrefix("CURRENT_TIMESTAMP") { return value }
        if extra?.uppercased().contains("DEFAULT_GENERATED") == true { return "(\(unescapedExpression(value)))" }
        // `b'101'`
        if kind.hasPrefix("bit") { return value }
        // `0x6162` for `'ab'` (observed on MySQL 8.4.13). Zero bytes at the
        // end are missing there, and an empty text stays empty.
        if kind.hasPrefix("binary") || kind.hasPrefix("varbinary"), value.hasPrefix("0x") { return value }
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
        return SQLQuoting.quoted(escaped, open: "'", close: "'")
    }

    /// The rows of `tables`, and on MariaDB also those of a table whose name
    /// differs from one of theirs only in case or accents: it compares names
    /// that way even where `p` and `P` are two tables. The reader of the rows
    /// keeps the names it asked for.
    ///
    /// One table is compared with `=`, which MariaDB answers at once from that
    /// table. It also takes `IN ('p', 'P')` for one name and answers for `p`
    /// alone. The empty name, which no table has, makes it look through the
    /// database and answer for both (observed with MariaDB 11.8.10 and 13.1.2).
    ///
    /// `alsoInLowerCase` finds what InnoDB stored in lower case, see
    /// `MySQLForeignKeys.mayMisspellParents`.
    static func condition(
        _ tables: [TableRef], _ schemaColumn: String, _ nameColumn: String, alsoInLowerCase: Bool = false
    ) -> String {
        func isOne(of names: [String], _ column: String) -> String {
            let spellings = Set(alsoInLowerCase ? names + names.map { $0.lowercased() } : names).sorted()
            let list = spellings.map { MySQLStringLiteral.render($0) }
            return list.count == 1 ? "\(column) = \(list[0])" : "\(column) IN (\(list.joined(separator: ", ")), '')"
        }
        let names = Dictionary(grouping: tables, by: { $0.database ?? "" }).mapValues { $0.map(\.name) }
        let conditions = names.keys.sorted().map { schema in
            "(\(isOne(of: [schema], schemaColumn)) AND \(isOne(of: names[schema] ?? [], nameColumn)))"
        }
        return conditions.count == 1 ? conditions[0] : "(\(conditions.joined(separator: " OR ")))"
    }

    /// Columns and indexes of `refs` in two queries, whatever their number,
    /// plus one to learn the connection's current schema when a ref names none.
    /// Each detail carries the ref it was asked for, and an empty
    /// `foreignKeys`, because the keys of a whole scope come from
    /// `foreignKeys(scope:)`. A table that no longer exists is left out.
    public func tableDetails(_ refs: [TableRef]) async throws -> [TableDetail] {
        guard !refs.isEmpty else { return [] }

        var currentSchema = defaultDatabase
        if currentSchema == nil, refs.contains(where: { $0.database == nil }),
           case .text(let name)? = try await connection.queryAll("SELECT DATABASE()").first?.first {
            currentSchema = name
        }
        func resolved(_ ref: TableRef) -> TableRef? {
            guard let schema = ref.database ?? currentSchema else { return nil }
            return TableRef(database: schema, name: ref.name)
        }

        let keys = Set(refs.compactMap(resolved))
        guard !keys.isEmpty else { return [] }
        let condition = Self.condition(Array(keys), "TABLE_SCHEMA", "TABLE_NAME")

        let columnRows = try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, COLUMN_KEY, EXTRA, VERSION()
            FROM information_schema.COLUMNS
            WHERE \(condition)
            ORDER BY TABLE_SCHEMA, TABLE_NAME, ORDINAL_POSITION
            """
        ).requiring(columns: 9)
        var columnsByRef: [TableRef: [ColumnInfo]] = [:]
        for row in columnRows {
            guard case .text(let schema) = row[0],
                  case .text(let table) = row[1],
                  case .text(let name) = row[2] else { continue }
            let type = row[3].displayString ?? ""
            let defaultValue = row[5].isNull ? nil : row[5].displayString
            columnsByRef[TableRef(database: schema, name: table), default: []].append(ColumnInfo(
                name: name,
                declaredType: type,
                isNullable: row[4].displayString == "YES",
                defaultValue: defaultValue,
                isPrimaryKey: row[6].displayString == "PRI",
                exactDefault: Self.exactDefault(defaultValue, type: type, extra: row[7].displayString, version: row[8].displayString)
            ))
        }

        let indexRows = try await connection.queryAll(
            """
            SELECT TABLE_SCHEMA, TABLE_NAME, INDEX_NAME, NON_UNIQUE, COLUMN_NAME, SUB_PART, COLLATION, INDEX_TYPE
            FROM information_schema.STATISTICS
            WHERE \(condition)
            ORDER BY TABLE_SCHEMA, TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX
            """
        ).requiring(columns: 8)
        // One row per key column. The per-table query groups them in SQL, where
        // GROUP_CONCAT skips a NULL name; a functional key part has none, so it
        // is skipped here the same way and the index is still listed.
        //
        // An index with such a part, or with one that holds a prefix of its
        // column (`SUB_PART`,
        // https://dev.mysql.com/doc/refman/8.4/en/information-schema-statistics-table.html),
        // does not keep two rows from agreeing on whole columns. `COLLATION`
        // is A for ascending, D for descending and NULL for not sorted.
        //
        // The rows of an index need not follow each other: MariaDB sorts the
        // tables `p` and `P` as equal.
        var indexes: [(ref: TableRef, name: String, isUnique: Bool, columns: [String], hasWholeColumns: Bool, orders: Set<String>)] = []
        var places: [[[UInt8]]: Int] = [:]
        for row in indexRows {
            guard case .text(let schema) = row[0],
                  case .text(let table) = row[1],
                  case .text(let name) = row[2] else { continue }
            let id = [schema, table, name].map { Array($0.utf8) }
            let place = places[id] ?? indexes.count
            if place == indexes.count {
                places[id] = place
                let nonUnique: Bool = if case .int(let n) = row[3] { n != 0 } else { true }
                indexes.append((
                    ref: TableRef(database: schema, name: table), name: name,
                    isUnique: !nonUnique, columns: [], hasWholeColumns: true, orders: []
                ))
            }
            if row[4].isNull || !row[5].isNull { indexes[place].hasWholeColumns = false }
            if case .text(let column) = row[4] { indexes[place].columns.append(column) }
            let isHash = row[7].displayString?.uppercased() == "HASH"
            indexes[place].orders.insert(row[6].isNull || isHash ? "" : row[6].displayString ?? "")
        }
        let indexesByRef = Dictionary(grouping: indexes, by: { $0.ref })

        var seen = Set<TableRef>()
        return refs.compactMap { ref in
            // A table has at least one column, so a key without any is gone.
            guard let key = resolved(ref), let columns = columnsByRef[key], seen.insert(key).inserted else {
                return nil
            }
            let own = indexesByRef[key] ?? []
            return TableDetail(
                ref: ref, columns: columns,
                indexes: own.map { IndexInfo(name: $0.name, isUnique: $0.isUnique, columns: $0.columns) },
                foreignKeys: [],
                uniqueKeys: own.filter { $0.isUnique && $0.hasWholeColumns }
                    .map { UniqueKey(name: $0.name, columns: $0.columns, isUnordered: $0.orders != ["A"] && $0.orders != ["D"]) }
            )
        }
    }

    /// SQL condition on the schema name `column` for `scope`. A MySQL schema is
    /// a database, and a profile usually names the one it works in, as the
    /// sidebar's listing does: the default scope is then that database alone,
    /// so the names of every other database on a shared server reach neither
    /// the stored schema nor what is built from it. Only a connection with no
    /// database selected (`DATABASE()` is NULL,
    /// https://dev.mysql.com/doc/refman/8.4/en/information-functions.html#function_database)
    /// takes every database but the server's own four. An explicit selection
    /// may still name any database.
    func scopeFilter(_ scope: SchemaScope, schemaColumn column: String) async throws -> String {
        switch scope {
        case .allUserSchemas:
            if let defaultDatabase { return "\(column) = \(MySQLStringLiteral.render(defaultDatabase))" }
            return try Self.defaultScopeFilter(answer: try await connection.queryAll("SELECT DATABASE()"), schemaColumn: column)
        case .schemas(let names):
            guard !names.isEmpty else { return "FALSE" }
            return "\(column) IN (" + names.map { MySQLStringLiteral.render($0) }.joined(separator: ", ") + ")"
        }
    }

    /// The default scope's filter from the answer to `SELECT DATABASE()`:
    /// the connection's database, or every user database when the answer is NULL.
    static func defaultScopeFilter(answer: [[BerryValue]], schemaColumn column: String) throws -> String {
        switch answer.first?.first {
        case .text(let current)?:
            return "\(column) = \(MySQLStringLiteral.render(current))"
        case .null?:
            break
        default:
            // Neither a name nor NULL: nothing is known about the connection's
            // database, and reading every database would be the wrong guess.
            throw DriverError.queryFailed(message: "Could not read the connection's current database", code: nil)
        }
        return "\(column) NOT IN (" + Self.systemSchemas.map { "'\($0)'" }.joined(separator: ", ") + ")"
    }
}
