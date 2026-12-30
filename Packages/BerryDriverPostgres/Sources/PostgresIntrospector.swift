import BerryDriverKit
import Foundation

/// Introspection via pg_catalog — faster and more accurate than
/// information_schema. For Postgres, SchemaObject's
/// `database` field means SCHEMA (namespace).
public struct PostgresIntrospector: ValueTypeReading, CheckConditionReading, TableTriggerReading, CatalogReadScoping {
    let connection: PostgresDriverConnection
    private let dialect = PostgresDialect()

    /// A pass reads through the connection's scope.
    public func beginCatalogReads() async throws -> CatalogReadScope? {
        try await connection.beginCatalogReads()
    }

    public func endCatalogReads(_ scope: CatalogReadScope, commit: Bool) async {
        await connection.endCatalogReads(scope, commit: commit)
    }

    /// The databases this account can connect to.
    public func databases() async throws -> [DatabaseInfo] {
        let rows = try await connection.queryAll(
            """
            SELECT datname, datistemplate FROM pg_database
            WHERE datallowconn AND has_database_privilege(oid, 'CONNECT')
            ORDER BY datname
            """
        ).requiring(columns: 2)
        return rows.compactMap { row in
            guard case .text(let name) = row[0] else { return nil }
            return DatabaseInfo(name: name, isSystem: row[1] == .bool(true))
        }
    }

    public func objects(in database: String?) async throws -> [SchemaObject] {
        let filter = database.map { schema in
            "AND n.nspname = \(dialect.stringLiteral(schema))"
        } ?? "AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')"

        let relRows = try await connection.queryAll(
            """
            SELECT n.nspname, c.relname, c.relkind::text
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'v', 'm', 'p') \(filter)
            ORDER BY n.nspname, c.relkind, c.relname
            """
        ).requiring(columns: 3)
        var result: [SchemaObject] = relRows.compactMap { row in
            guard case .text(let schema) = row[0],
                  case .text(let name) = row[1],
                  case .text(let kind) = row[2] else { return nil }
            let objectKind: SchemaObjectKind = (kind == "v" || kind == "m") ? .view : .table
            return SchemaObject(kind: objectKind, name: name, database: schema)
        }

 // Functions & procedures. Per-overload signature in object.name
        // so each overloaded function is listed separately on the sidebar and
        // opens its own exact DDL tab.
        let routineRows = try await connection.queryAll(
            """
            SELECT n.nspname, p.proname, p.prokind::text, pg_get_function_identity_arguments(p.oid) AS args
            FROM pg_proc p
            JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE p.prokind IN ('f', 'p') \(filter)
            ORDER BY n.nspname, p.proname, p.oid
            """
        ).requiring(columns: 4)
        result += routineRows.compactMap { row in
            guard case .text(let schema) = row[0],
                  case .text(let name) = row[1],
                  case .text(let kind) = row[2] else { return nil }
            let fullName = "\(name)(\(row.text(3) ?? ""))"
            return SchemaObject(kind: kind == "p" ? .procedure : .function, name: fullName, database: schema)
        }

 // Triggers — DISTINCT so a name shared across tables shows once.
        let triggerRows = try await connection.queryAll(
            """
            SELECT DISTINCT n.nspname, t.tgname
            FROM pg_trigger t
            JOIN pg_class c ON c.oid = t.tgrelid
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE NOT t.tgisinternal \(filter)
            ORDER BY n.nspname, t.tgname
            """
        ).requiring(columns: 2)
        result += triggerRows.compactMap { row in
            guard case .text(let schema) = row[0], case .text(let name) = row[1] else { return nil }
            return SchemaObject(kind: .trigger, name: name, database: schema)
        }

        return result
    }

    /// The bit of `tgtype` for each event
    /// (https://github.com/postgres/postgres/blob/REL_18_STABLE/src/include/catalog/pg_trigger.h).
    static let triggerEvents: [(bit: Int64, event: TableTrigger.Event)] = [(4, .insert), (8, .delete), (16, .update)]

    /// A trigger that is enabled for replicas alone does not run here. Those
    /// of a partition run for the rows it holds, and those it has from its
    /// table are marked as internal by PostgreSQL 11 to 14, which their
    /// dependence on another trigger tells from the others
    /// (https://github.com/postgres/postgres/blob/REL_16_STABLE/src/bin/psql/describe.c).
    /// A rule can write to other tables as a trigger does; the numbers of its
    /// events are in
    /// https://www.postgresql.org/docs/current/catalog-pg-rewrite.html.
    public func triggers(of table: TableRef) async throws -> [TableTrigger] {
        let name = dialect.stringLiteral(dialect.quoteIdentifier(table.database ?? "public") + "." + dialect.quoteIdentifier(table.name))
        let events = Self.triggerEvents.map { "(\($0.bit), '\($0.event.rawValue)')" }.joined(separator: ", ")
        return TableTrigger.reading(try await connection.queryAll(
            """
            WITH RECURSIVE held AS (
                SELECT \(name)::regclass::oid AS id
                UNION ALL
                SELECT i.inhrelid FROM pg_inherits i JOIN held h ON i.inhparent = h.id
            )
            SELECT t.tgname::text, e.name
            FROM pg_trigger t JOIN held h ON h.id = t.tgrelid
            JOIN (VALUES \(events)) AS e(bit, name) ON t.tgtype::int & e.bit <> 0
            WHERE t.tgenabled NOT IN ('D', 'R') AND (NOT t.tgisinternal OR (
                current_setting('server_version_num')::int < 150000 AND EXISTS (
                    SELECT 1 FROM pg_depend d
                    WHERE d.classid = 'pg_trigger'::regclass AND d.objid = t.oid AND d.refclassid = 'pg_trigger'::regclass
                )
            ))
            UNION
            SELECT r.rulename::text, e.name
            FROM pg_rewrite r
            JOIN (VALUES ('2', 'UPDATE'), ('3', 'INSERT'), ('4', 'DELETE')) AS e(type, name) ON r.ev_type::text = e.type
            WHERE r.ev_class = \(name)::regclass AND r.ev_enabled NOT IN ('D', 'R')
            """
        ))
    }

    /// The actions of a foreign key pass row security
    /// (https://www.postgresql.org/docs/current/ddl-rowsecurity.html).
    public func rowLimits(of table: TableRef, followedBy others: [TableRef]) async throws -> RowLimits {
        let tables = [table] + others
        let names = tables.enumerated().map { index, table in
            "(\(index), \(dialect.stringLiteral(table.database ?? "public")), \(dialect.stringLiteral(table.name)))"
        }
        let rows = try await connection.queryAll(
            """
            SELECT v.place FROM (VALUES \(names.joined(separator: ", "))) AS v(place, home, title)
            JOIN pg_namespace n ON n.nspname = v.home JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = v.title
            WHERE row_security_active(c.oid)
            """
        )
        var limits = RowLimits()
        limits.filteredTables = Set(rows.compactMap { $0.item(0, of: tables) })
        let name = dialect.stringLiteral(dialect.quoteIdentifier(table.database ?? "public") + "." + dialect.quoteIdentifier(table.name))
        limits.tablesBelow = try await tablesBelow(name)
        if limits.tablesBelow != .none { limits.keysBelow = try await keysBelow(name) }
        return limits
    }

    /// Partitions have the columns of their table and no others
    /// (https://www.postgresql.org/docs/current/ddl-partitioning.html), a
    /// table that inherits can add some, and an INSERT is not routed to it
    /// (https://www.postgresql.org/docs/current/ddl-inherit.html).
    private func tablesBelow(_ name: String) async throws -> RowLimits.TablesBelow {
        let rows = try await connection.queryAll(
            """
            SELECT c.relkind = 'p' FROM pg_class c
            WHERE c.oid = \(name)::regclass AND EXISTS (SELECT 1 FROM pg_inherits i WHERE i.inhparent = c.oid)
            """
        )
        guard let row = rows.first else { return .none }
        return row.flag(0) ? .partitions : .inheriting
    }

    /// Without the copies that PostgreSQL makes for the partitions of the
    /// table a foreign key names, see `foreignKeyConstraints`.
    private func keysBelow(_ name: String) async throws -> [RowLimits.KeyBelow] {
        let rows = try await connection.queryAll(
            """
            WITH RECURSIVE held AS (
                SELECT i.inhrelid AS id FROM pg_inherits i WHERE i.inhparent = \(name)::regclass
                UNION
                SELECT i.inhrelid FROM pg_inherits i JOIN held h ON i.inhparent = h.id
            ), candidate AS (
                SELECT d.objid FROM pg_depend d JOIN held h ON h.id = d.refobjid
                WHERE d.refclassid = 'pg_class'::regclass AND d.classid = 'pg_constraint'::regclass
            )
            SELECT n.nspname::text, c.relname::text, \(Self.columnNames("con.confkey", of: "con.confrelid")),
                   con.confdeltype NOT IN ('a', 'r')
            FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE con.oid IN (SELECT objid FROM candidate) AND con.confrelid IN (SELECT id FROM held)
              AND con.contype = 'f' AND con.conparentid = 0
              AND (con.confdeltype NOT IN ('a', 'r') OR con.confupdtype NOT IN ('a', 'r'))
            ORDER BY con.oid
            """
        ).requiring(columns: 4)
        return try rows.compactMap { row in
            guard let schema = row.text(0), let source = row.text(1), let columns = try Self.names(row[2]) else { return nil }
            return RowLimits.KeyBelow(
                source: TableRef(database: schema, name: source), columns: columns, changesRowsOnDelete: row.flag(3)
            )
        }
    }

    /// A domain can be one over another domain, and only the innermost has the
    /// precision.
    public func valueTypes(in table: TableRef) async throws -> [String: ColumnValueType] {
        let name = dialect.stringLiteral(dialect.quoteIdentifier(table.database ?? "public") + "." + dialect.quoteIdentifier(table.name))
        let rows = try await connection.queryAll(
            """
            WITH RECURSIVE held AS (
                SELECT a.attname, a.atttypid AS type, a.atttypmod AS modifier FROM pg_attribute a
                WHERE a.attrelid = \(name)::regclass AND a.attnum > 0 AND NOT a.attisdropped
                UNION ALL
                SELECT h.attname, d.typbasetype, d.typtypmod FROM held h JOIN pg_type d ON d.oid = h.type WHERE d.typtype = 'd'
            )
            SELECT h.attname, format_type(h.type, h.modifier),
                   CASE WHEN t.typtype = 'e' THEN to_json(ARRAY(
                       SELECT e.enumlabel::text FROM pg_enum e WHERE e.enumtypid = t.oid ORDER BY e.enumsortorder
                   ))::text END
            FROM held h JOIN pg_type t ON t.oid = h.type WHERE t.typtype <> 'd'
            """
        ).requiring(columns: 3)
        var types: [String: ColumnValueType] = [:]
        for row in rows {
            guard case .text(let column) = row[0], case .text(var type) = row[1] else { continue }
            if type == "money" { type += try await moneyDigits() }
            var labels: [String]?
            if case .text(let json) = row[2] { labels = try JSONDecoder().decode([String].self, from: Data(json.utf8)) }
            types[column] = ColumnValueType(name: type, labels: labels)
        }
        return types
    }

    /// The definition also says whether a check is enforced. The column for
    /// it, `conenforced`, is new in PostgreSQL 18.
    public func checkConditions(of table: TableRef) async throws -> [TableCheck] {
        let name = dialect.stringLiteral(dialect.quoteIdentifier(table.database ?? "public") + "." + dialect.quoteIdentifier(table.name))
        return try await connection.queryAll(
            """
            SELECT pg_get_constraintdef(k.oid) FROM pg_constraint k
            WHERE k.conrelid = \(name)::regclass AND k.contype = 'c' ORDER BY k.conname
            """
        ).compactMap { $0.text(0).flatMap { Self.check(named: nil, $0) } }
    }

    /// How many digits `money` keeps after the point, in brackets.
    /// `lc_monetary` decides, and no function tells
    /// (https://www.postgresql.org/docs/current/datatype-money.html).
    private func moneyDigits() async throws -> String {
        let kept = "SELECT count(*) FROM generate_series(1, 6) AS place WHERE (10::numeric ^ -place)::money <> 0::money"
        let rows = try await connection.queryAll(kept)
        guard let digits = rows.first?.first?.displayString else { return "" }
        return "(\(digits))"
    }

    public func tableDetail(_ ref: TableRef) async throws -> TableDetail {
        // regclass downcases UNQUOTED identifiers, so a PascalCase or
        // reserved-word table (e.g. "User") wouldn't resolve — double-quote both
        // parts inside the literal so the exact name is used. The whole thing is
        // a single-quoted SQL literal, so single quotes are still escaped.
        let qualified = dialect.stringLiteral(
            dialect.quoteIdentifier(ref.database ?? "public") + "." + dialect.quoteIdentifier(ref.name)
        )

        let columnRows = try await connection.queryAll(
            """
            SELECT a.attname,
                   format_type(a.atttypid, a.atttypmod),
                   NOT a.attnotnull,
                   pg_get_expr(d.adbin, d.adrelid),
                   COALESCE((
                       SELECT TRUE FROM pg_index i
                       WHERE i.indrelid = a.attrelid AND i.indisprimary
                         AND a.attnum = ANY(i.indkey)
                   ), FALSE)
            FROM pg_attribute a
            LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE a.attrelid = \(qualified)::regclass
              AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """
        ).requiring(columns: 5)
        let columns: [ColumnInfo] = columnRows.compactMap { row in
            guard case .text(let name) = row[0], case .text(let type) = row[1] else { return nil }
            let nullable: Bool = if case .bool(let b) = row[2] { b } else { true }
            let defaultValue = row[3].displayString
            let pk: Bool = if case .bool(let b) = row[4] { b } else { false }
            return ColumnInfo(
                name: name, declaredType: type, isNullable: nullable,
                defaultValue: defaultValue, isPrimaryKey: pk
            )
        }

        let indexRows = try await connection.queryAll(
            """
            SELECT ic.relname, i.indisunique,
                   array_to_string(ARRAY(
                       SELECT a.attname FROM unnest(i.indkey) WITH ORDINALITY k(attnum, ord)
                       JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
                       ORDER BY k.ord
                   ), ',')
            FROM pg_index i
            JOIN pg_class ic ON ic.oid = i.indexrelid
            WHERE i.indrelid = \(qualified)::regclass
            ORDER BY ic.relname
            """
        ).requiring(columns: 3)
        let indexes: [IndexInfo] = indexRows.compactMap { row in
            guard case .text(let name) = row[0] else { return nil }
            let unique: Bool = if case .bool(let b) = row[1] { b } else { false }
            let cols: [String] = if case .text(let joined) = row[2] {
                joined.split(separator: ",").map(String.init)
            } else { [] }
            return IndexInfo(name: name, isUnique: unique, columns: cols)
        }

        let fkRows = try await connection.queryAll(
            """
            SELECT att.attname, fn.nspname, ft.relname, fatt.attname, c.confdeltype::text, c.confupdtype::text
            FROM pg_constraint c
            JOIN pg_class ft ON ft.oid = c.confrelid
            JOIN pg_namespace fn ON fn.oid = ft.relnamespace
            JOIN unnest(c.conkey) WITH ORDINALITY AS ck(attnum, ord) ON TRUE
            JOIN unnest(c.confkey) WITH ORDINALITY AS fk(attnum, ord) ON fk.ord = ck.ord
            JOIN pg_attribute att ON att.attrelid = c.conrelid AND att.attnum = ck.attnum
            JOIN pg_attribute fatt ON fatt.attrelid = c.confrelid AND fatt.attnum = fk.attnum
            WHERE c.contype = 'f' AND c.conrelid = \(qualified)::regclass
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
                onDelete: Self.foreignKeyAction(row[4]),
                onUpdate: Self.foreignKeyAction(row[5])
            )
        }

        return TableDetail(ref: ref, columns: columns, indexes: indexes, foreignKeys: foreignKeys)
    }

    /// `confdeltype` and `confupdtype`
    /// (https://www.postgresql.org/docs/16/catalog-pg-constraint.html).
    private static func foreignKeyAction(_ code: BerryValue) -> ForeignKeyAction? {
        switch code {
        case .text("a"): .noAction
        case .text("r"): .restrict
        case .text("c"): .cascade
        case .text("n"): .setNull
        case .text("d"): .setDefault
        default: nil
        }
    }

    /// The server's own estimate of the rows, the size of
    /// `PostgresDriverConnection.tableSizeSQL` and the comment, without a scan
    /// of the table. PostgreSQL has no storage engine, so `engine` is always
    /// nil.
    ///
    /// The estimate is `reltuples`, which ANALYZE, VACUUM and some statements
    /// such as CREATE INDEX set together with `relpages`. Before that it is -1,
    /// and before version 14 both are 0
    /// (https://www.postgresql.org/docs/current/catalog-pg-class.html). A 0
    /// beside pages is thus an estimate too, that of a table emptied with
    /// DELETE. Without an estimate a table has 0 rows when its file is empty,
    /// and otherwise the number is not known. The rows of a foreign table are
    /// in no file here, so an empty one says nothing about them.
    ///
    /// `pg_stat_get_live_tuples` is not used: it is 0 for a table with rows
    /// once the counters were reset, which a crash and a start from a base
    /// backup, as of a standby, do too
    /// (https://www.postgresql.org/docs/current/monitoring-stats.html).
    ///
    /// A partitioned table has no rows of its own, so its number is that of its
    /// partitions together, at any depth and found as for the size. `sum`
    /// leaves out what is NULL, so the rows are added up only when those of
    /// every partition are known.
    public func tableStats(_ ref: TableRef) async throws -> TableStats {
        let qualified = dialect.stringLiteral(
            dialect.quoteIdentifier(ref.database ?? "public") + "." + dialect.quoteIdentifier(ref.name)
        )
        let size = connection.tableSizeSQL(of: "\(qualified)::regclass", in: "pg_catalog")
        let rows = try await connection.queryAll(
            """
            WITH RECURSIVE parts(id, kind, tuples, pages) AS (
                SELECT c.oid, c.relkind::text, c.reltuples::float8, c.relpages
                FROM pg_catalog.pg_class c WHERE c.oid = \(qualified)::regclass
                UNION ALL
                SELECT c.oid, c.relkind::text, c.reltuples::float8, c.relpages
                FROM parts p
                JOIN pg_catalog.pg_inherits i ON i.inhparent = p.id AND p.kind = 'p'
                JOIN pg_catalog.pg_class c ON c.oid = i.inhrelid
            )
            SELECT
                (SELECT CASE WHEN bool_and(e.known IS NOT NULL) THEN sum(e.known)::bigint END
                 FROM (SELECT CASE WHEN p.tuples > 0 OR (p.tuples = 0 AND p.pages > 0) THEN p.tuples
                                   WHEN p.kind <> 'f' AND pg_relation_size(p.id) = 0 THEN 0 END AS known
                       FROM parts p WHERE p.kind IN ('r', 'm', 'f')) e),
                \(size.bytes),
                obj_description(\(qualified)::regclass, 'pg_class'),
                (SELECT CASE WHEN bool_or(p.kind = 'p') THEN count(*) FILTER (WHERE p.kind <> 'p') END FROM parts p),
                (SELECT CASE WHEN bool_and(s.refreshed IS NOT NULL) THEN extract(epoch FROM min(s.refreshed))::bigint END
                 FROM (SELECT greatest(pg_stat_get_last_vacuum_time(p.id), pg_stat_get_last_autovacuum_time(p.id),
                                       pg_stat_get_last_analyze_time(p.id), pg_stat_get_last_autoanalyze_time(p.id)) AS refreshed
                       FROM parts p WHERE p.kind = 'f' OR (p.kind IN ('r', 'm') AND pg_relation_size(p.id) > 0)) s),
                (SELECT bool_and(p.kind <> 'f' AND pg_relation_size(p.id) = 0) FROM parts p WHERE p.kind IN ('r', 'm', 'f'))
            """
        ).requiring(columns: 6)
        guard let row = rows.first else {
            return TableStats(estimatedRowCount: nil, sizeBytes: nil, engine: nil, comment: nil)
        }
        let counted: Int64? = if case .int(let n) = row[0] { n } else { nil }
        let bytes: Int64? = if case .int(let n) = row[1] { n } else { nil }
        let comment: String? = if case .text(let c) = row[2] { c } else { nil }
        let partitions: Int64? = if case .int(let n) = row[3] { n } else { nil }
        // Without a partition no row can be stored.
        let rowCount = partitions == 0 ? 0 : counted
        if rowCount == 0, partitions == 0 || row[5] == .bool(true) {
            return TableStats(
                estimatedRowCount: 0, sizeBytes: bytes, engine: nil, comment: comment, partitionCount: partitions,
                rowEvidence: Evidence(count: .exact, source: .emptyStorage)
            )
        }
        // The server notes when VACUUM and ANALYZE ran, until its counters
        // are reset
        // (https://www.postgresql.org/docs/current/monitoring-stats.html).
        // Statements such as CREATE INDEX refresh the estimate too, so it can
        // be newer than this time. A VACUUM that reads few pages can leave the
        // earlier one
        // (https://github.com/postgres/postgres/blob/REL_16_STABLE/src/backend/commands/vacuum.c,
        // `vac_estimate_reltuples`). Of several partitions the one refreshed
        // longest ago counts. An empty one has no statistics and needs none.
        let age: Evidence.Age = if case .int(let n) = row[4] {
            .refreshed(Date(timeIntervalSince1970: TimeInterval(n)))
        } else {
            .notGiven
        }
        return TableStats(
            estimatedRowCount: rowCount, sizeBytes: bytes, engine: nil, comment: comment, partitionCount: partitions,
            rowEvidence: Evidence(count: .estimate, source: .statistics(age), refreshCommand: "ANALYZE")
        )
    }

    public func ddl(of object: SchemaObject) async throws -> String {
        let schema = object.database ?? "public"
        switch object.kind {
        case .view:
            guard let view = try await table(TableRef(database: schema, name: object.name)).relations.first, view.isView else {
                throw DriverError.queryFailed(message: "Cannot fetch view definition", code: nil)
            }
            return PostgresCatalog.createView(view)
        case .function, .procedure:
            // Match by schema + full signature OR bare proname
            let rows = try await connection.queryAll(
                """
                SELECT pg_get_functiondef(p.oid)
                FROM pg_proc p
                JOIN pg_namespace n ON n.oid = p.pronamespace
                WHERE n.nspname = \(dialect.stringLiteral(schema))
                  AND (
                    (p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')') = \(dialect.stringLiteral(object.name))
                    OR p.proname = \(dialect.stringLiteral(object.name))
                  )
                  AND p.prokind IN ('f', 'p')
                ORDER BY p.oid
                """
            )
            let defs = rows.compactMap { row -> String? in
                if case .text(let def)? = row.first { return def } else { return nil }
            }
            guard !defs.isEmpty else {
                throw DriverError.queryFailed(message: "Cannot fetch routine definition", code: nil)
            }
            return defs.joined(separator: "\n\n")
        case .trigger:
            let rows = try await connection.queryAll(
                """
                SELECT pg_get_triggerdef(t.oid)
                FROM pg_trigger t
                JOIN pg_class c ON c.oid = t.tgrelid
                JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE NOT t.tgisinternal
                  AND t.tgname = \(dialect.stringLiteral(object.name))
                  AND n.nspname = \(dialect.stringLiteral(schema))
                """
            )
            let defs = rows.compactMap { row -> String? in
                if case .text(let def)? = row.first { return def } else { return nil }
            }
            guard !defs.isEmpty else {
                throw DriverError.queryFailed(message: "Cannot fetch trigger definition", code: nil)
            }
            return defs.joined(separator: ";\n\n") + ";"
        default:
            let catalog = try await table(TableRef(database: schema, name: object.name))
            guard let table = catalog.relations.first else {
                throw DriverError.queryFailed(message: "Cannot fetch definition for \(object.name)", code: nil)
            }
            return catalog.text(of: table)
        }
    }

    // MARK: - Bulk introspection

    public var bulkIntrospection: Bool { true }

    /// Always nil, so the caller lists the catalog on every check. The cheap
    /// candidate is the row-change counters of `pg_class`, `pg_attribute`,
    /// `pg_constraint` and `pg_index` in `pg_stat_sys_tables`, summed with the
    /// number of relations in scope, but those counters can trail a DDL
    /// statement of a session that stays connected
    /// (https://www.postgresql.org/docs/16/monitoring-stats.html). Measured
    /// against PostgreSQL 16 (postgres:16-alpine), polling from a second
    /// connection every 100 ms: a CREATE TABLE showed after 2 to 5 ms, only
    /// because the relation count moves at once. An ALTER TABLE ADD COLUMN
    /// showed after 2 to 4 ms when its session disconnected right after it, and
    /// not within 3 s when the session stayed connected. A psql session that
    /// ran the ALTER at once after connecting moved the counters after 10.2 s;
    /// one that waited 2 s first moved them at once. So the lag appears when a
    /// statement follows another within about a second, and a token that
    /// misses an ALTER typed into a connected SQL editor would report the
    /// catalog as unchanged until some later change.
    public func schemaVersionToken(scope: SchemaScope) async throws -> String? { nil }

    /// Partition children are left out and a partitioned table is listed as a
    /// table. The fingerprint hashes, per relation, each live column's name,
    /// formatted type, NOT NULL flag and default expression, in column order,
    /// and each index's oid, name, uniqueness, primary-key flag and key
    /// columns, so a changed default or a renamed index changes it. It does
    /// not see a replaced view body that keeps the same columns. System
    /// columns are skipped, and `attisdropped` hides dropped ones, which stay
    /// in `pg_attribute` (https://www.postgresql.org/docs/16/catalog-pg-attribute.html).
    ///
    /// The type is hashed as `format_type` writes it, with its modifier,
    /// rather than as its oid: renaming a user-defined type keeps the oid and
    /// changes the name every column of that type reads as. The primary-key
    /// flag is hashed because `ADD PRIMARY KEY USING INDEX` on columns already
    /// `NOT NULL` changes nothing else the fingerprint sees
    /// (https://www.postgresql.org/docs/16/sql-altertable.html). Both were
    /// checked against PostgreSQL 16 (postgres:16-alpine) by the tests.
    public func objectSummaries(scope: SchemaScope) async throws -> [SchemaObjectSummary] {
        let rows = try await connection.queryAll(
            """
            SELECT n.nspname, c.relname, c.relkind::text,
                   md5(COALESCE((SELECT string_agg(a.attname || ':' || format_type(a.atttypid, a.atttypmod)
                                                   || ':' || a.attnotnull::text || ':' || a.atthasdef::text
                                                   || ':' || COALESCE(pg_get_expr(d.adbin, d.adrelid), ''),
                                                   ',' ORDER BY a.attnum)
                                   FROM pg_attribute a
                                   LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
                                  WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped), '')
                       || '|' ||
                       COALESCE((SELECT string_agg(i.indexrelid::text || ':' || i.indisunique::text
                                                   || ':' || i.indisprimary::text || ':' || i.indkey::text
                                                   || ':' || ic.relname,
                                                   ',' ORDER BY i.indexrelid)
                                   FROM pg_index i
                                   JOIN pg_class ic ON ic.oid = i.indexrelid
                                  WHERE i.indrelid = c.oid), '')) AS fingerprint
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'p', 'v', 'm') AND NOT c.relispartition AND \(Self.scopeFilter(scope))
            ORDER BY n.nspname, c.relname
            """
        ).requiring(columns: 4)
        return rows.compactMap { row in
            guard case .text(let schema) = row[0],
                  case .text(let name) = row[1],
                  case .text(let kind) = row[2] else { return nil }
            let fingerprint: String? = if case .text(let value) = row[3] { value } else { nil }
            return SchemaObjectSummary(
                ref: TableRef(database: schema, name: name),
                kind: (kind == "v" || kind == "m") ? .view : .table,
                fingerprint: fingerprint
            )
        }
    }

    /// One element per column pair, in key order, for keys whose own table is
    /// in scope; the referenced table may lie in any schema. PostgreSQL copies
    /// a key onto every partition of a partitioned table, on the referencing
    /// side and on the referenced side, and links each copy to the original
    /// through `conparentid`; keeping only the originals lists each key once
    /// and never names a partition child (verified against PostgreSQL 16,
    /// postgres:16-alpine; https://www.postgresql.org/docs/16/catalog-pg-constraint.html).
    public func foreignKeys(scope: SchemaScope) async throws -> [ForeignKeyRelation] {
        let rows = try await connection.queryAll(
            """
            SELECT sn.nspname, sc.relname, att.attname, tn.nspname, tc.relname, fatt.attname, con.conname
            FROM pg_constraint con
            JOIN pg_class sc ON sc.oid = con.conrelid
            JOIN pg_namespace sn ON sn.oid = sc.relnamespace
            JOIN pg_class tc ON tc.oid = con.confrelid
            JOIN pg_namespace tn ON tn.oid = tc.relnamespace
            JOIN unnest(con.conkey) WITH ORDINALITY AS ck(attnum, ord) ON TRUE
            JOIN unnest(con.confkey) WITH ORDINALITY AS fk(attnum, ord) ON fk.ord = ck.ord
            JOIN pg_attribute att ON att.attrelid = con.conrelid AND att.attnum = ck.attnum
            JOIN pg_attribute fatt ON fatt.attrelid = con.confrelid AND fatt.attnum = fk.attnum
            WHERE con.contype = 'f' AND con.conparentid = 0 AND \(Self.scopeFilter(scope, namespace: "sn.nspname"))
            ORDER BY sn.nspname, sc.relname, con.conname, ck.ord
            """
        ).requiring(columns: 7)
        return rows.compactMap { row in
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
    }

    /// PostgreSQL records what the query of a view refers to as dependencies
    /// of the view's `SELECT` rule, and shows them to every role
    /// (https://www.postgresql.org/docs/16/catalog-pg-depend.html,
    /// https://www.postgresql.org/docs/16/rules-views.html). Every view has that
    /// rule, so a view a compatible server lists without one is left out
    /// rather than reported as reading nothing.
    public func viewSources(scope: SchemaScope) async throws -> [ViewSources] {
        let rows = try await connection.queryAll(
            """
            SELECT DISTINCT n.nspname, c.relname, s.nspname, s.relname
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_rewrite r ON r.ev_class = c.oid AND r.ev_type = '1'
            LEFT JOIN (
                SELECT d.objid, sc.oid, sn.nspname, sc.relname
                FROM pg_depend d
                JOIN pg_class sc ON sc.oid = d.refobjid AND sc.relkind IN ('r', 'p', 'v', 'm', 'f')
                JOIN pg_namespace sn ON sn.oid = sc.relnamespace
                WHERE d.classid = 'pg_rewrite'::regclass AND d.refclassid = 'pg_class'::regclass
            ) s ON s.objid = r.oid AND s.oid <> c.oid
            WHERE c.relkind IN ('v', 'm') AND \(Self.scopeFilter(scope))
            """
        )
        return ViewSources.grouped(rows.compactMap { row in
            guard let schema = row.text(0), let name = row.text(1) else { return nil }
            return (TableRef(database: schema, name: name), row.text(3).map { TableRef(database: row.text(2), name: $0) })
        })
    }

    // MARK: - Whole keys

    /// `pg_catalog` hides nothing from a role: one without a privilege on
    /// either table, or on their schema, reads the same keys as the owner
    /// (checked with PostgreSQL 16.16 and 19.0). The tables are found by name
    /// and not with a cast to `regclass`, which fails without USAGE on the
    /// schema.
    ///
    /// PostgreSQL copies a key for partitions and links each copy to the key
    /// it came from through `conparentid`: from every partition of the
    /// child to the whole parent, and from the whole child to every
    /// partition of the parent. A table that was asked for gets the copy that
    /// is its own when it is a partition, and the key as it was declared
    /// otherwise. A copy of the second kind has a name PostgreSQL made up,
    /// such as `orders_customer_id_fkey1`.
    ///
    /// Keys that point at a table are found through `pg_depend`, which has an
    /// index on what is depended upon
    /// (https://www.postgresql.org/docs/current/catalog-pg-depend.html);
    /// `pg_constraint` has none on `confrelid` and would be read whole.
    ///
    /// A key works through triggers on both tables, and `ALTER TABLE ...
    /// DISABLE TRIGGER ALL` on either one stops them while `convalidated`
    /// stays true. `tgenabled` is then `D`, or `R` for a trigger that fires
    /// only while a replica applies changes
    /// (https://www.postgresql.org/docs/current/catalog-pg-trigger.html).
    /// Whether the rows still match is not known from then on.
    public func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
        let ownCopy = "(up.oid IS NULL OR up.conrelid <> con.conrelid)"
        let ownKeys = "SELECT c.oid FROM pg_constraint c WHERE c.contype = 'f' AND c.conrelid = ANY (ARRAY(SELECT oid FROM asked))"
        // An array is read once. Joined instead, a server that has not
        // analyzed its catalog since the tables came looks for the keys again
        // for every key it has: 18 s for 500 of 2,000 tables
        // (PostgreSQL 16.16).
        let isCandidate = "con.oid = ANY (ARRAY(SELECT oid FROM candidate))"
        let source: String, condition: String
        switch reach {
        case .touching(let tables):
            guard !tables.isEmpty else { return [] }
            source = """
                WITH asked AS (\(oids(of: tables))), candidate AS (
                    \(ownKeys)
                    UNION
                    SELECT d.objid FROM pg_depend d
                    WHERE d.refclassid = 'pg_class'::regclass AND d.refobjid IN (SELECT oid FROM asked)
                      AND d.classid = 'pg_constraint'::regclass
                )
                """
            condition = """
                \(isCandidate)
                  AND ((con.conrelid IN (SELECT oid FROM asked) AND \(ownCopy))
                       OR (con.confrelid IN (SELECT oid FROM asked) AND (up.oid IS NULL OR up.confrelid <> con.confrelid)))
                """
        case .from(let tables):
            guard !tables.isEmpty else { return [] }
            source = "WITH asked AS (\(oids(of: tables))), candidate AS (\(ownKeys))"
            condition = "\(isCandidate) AND \(ownCopy)"
        case .inScope(let scope):
            source = ""
            condition = "con.conparentid = 0 AND \(Self.scopeFilter(scope, namespace: "sn.nspname"))"
        }
        // `conperiod` and `conenforced` are new in PostgreSQL 18 and
        // `confdelsetcols` in 15. Read through JSON, a column the server does
        // not have is NULL instead of an error.
        let rows = try await connection.queryAll(
            """
            \(source)
            SELECT sn.nspname, sc.relname, tn.nspname, tc.relname, con.conname,
                   \(Self.columnNames("con.conkey", of: "con.conrelid")),
                   \(Self.columnNames("con.confkey", of: "con.confrelid")),
                   con.confdeltype::text, con.confupdtype::text,
                   CASE WHEN jsonb_typeof(all_columns.value -> 'confdelsetcols') = 'array' THEN (
                       SELECT json_agg(a.attname ORDER BY s.ord)::text
                       FROM jsonb_array_elements_text(all_columns.value -> 'confdelsetcols') WITH ORDINALITY s(attnum, ord)
                       JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = s.attnum::int2
                   ) END,
                   COALESCE((all_columns.value ->> 'conenforced')::boolean, TRUE) AND NOT switched_off.value,
                   CASE WHEN con.convalidated AND switched_off.value THEN NULL ELSE con.convalidated END,
                   COALESCE((all_columns.value ->> 'conperiod')::boolean, FALSE),
                   CASE WHEN con.confmatchtype = 'f' THEN 'MATCH FULL' END,
                   CASE WHEN con.condeferred THEN 'DEFERRABLE INITIALLY DEFERRED' WHEN con.condeferrable THEN 'DEFERRABLE' END
            FROM pg_constraint con
            LEFT JOIN pg_constraint up ON up.oid = con.conparentid
            JOIN pg_class sc ON sc.oid = con.conrelid
            JOIN pg_namespace sn ON sn.oid = sc.relnamespace
            JOIN pg_class tc ON tc.oid = con.confrelid
            JOIN pg_namespace tn ON tn.oid = tc.relnamespace
            CROSS JOIN LATERAL (SELECT to_jsonb(con) AS value OFFSET 0) all_columns
            CROSS JOIN LATERAL (
                SELECT EXISTS (
                    SELECT 1 FROM pg_trigger t WHERE t.tgconstraint = con.oid AND t.tgenabled IN ('D', 'R')
                ) AS value OFFSET 0
            ) switched_off
            WHERE con.contype = 'f' AND \(condition)
            ORDER BY sn.nspname, sc.relname, con.conname
            """
        ).requiring(columns: 15)
        return try rows.compactMap { row in
            guard let schema = row.text(0), let table = row.text(1),
                  let parentSchema = row.text(2), let parent = row.text(3),
                  let columns = try Self.names(row[5]), let referenced = try Self.names(row[6]) else { return nil }
            return ForeignKeyConstraint(
                source: TableRef(database: schema, name: table), target: TableRef(database: parentSchema, name: parent),
                name: row.text(4), ordinal: 0,
                pairs: zip(columns, referenced).map { .init(column: $0, referencedColumn: $1) },
                onDelete: Self.foreignKeyAction(row[7]), onDeleteColumns: try Self.names(row[9]),
                onUpdate: Self.foreignKeyAction(row[8]),
                isEnforced: row.flag(10), isValidated: row[11].isNull ? nil : row.flag(11), matchesPeriod: row.flag(12),
                match: row.text(13), attributes: row.text(14)
            )
        }
    }

    /// No partitions, as in `objectSummaries`, and no fingerprint.
    public func tableRefs(in scope: SchemaScope) async throws -> [TableRef] {
        let rows = try await connection.queryAll(
            """
            SELECT n.nspname, c.relname
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition AND \(Self.scopeFilter(scope))
            ORDER BY n.nspname, c.relname
            """
        )
        return rows.compactMap { row in
            row.text(0).flatMap { schema in row.text(1).map { TableRef(database: schema, name: $0) } }
        }
    }

    private func oids(of tables: [TableRef]) -> String {
        let names = tables.map { "(\(dialect.stringLiteral($0.database ?? "public")), \(dialect.stringLiteral($0.name)))" }
        return """
            SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE (n.nspname, c.relname) IN (\(names.joined(separator: ", ")))
            """
    }

    /// SQL for the names of the columns whose numbers `numbers` holds, in
    /// that order, as a JSON array: a name may contain any separator.
    private static func columnNames(_ numbers: String, of table: String, first count: String? = nil) -> String {
        """
        to_json(ARRAY(
            SELECT a.attname::text FROM unnest(\(numbers)) WITH ORDINALITY k(attnum, ord)
            JOIN pg_attribute a ON a.attrelid = \(table) AND a.attnum = k.attnum
            \(count.map { "WHERE k.ord <= \($0)" } ?? "") ORDER BY k.ord
        ))::text
        """
    }

    static func names(_ value: BerryValue) throws -> [String]? {
        guard case .text(let json) = value else { return nil }
        return try JSONDecoder().decode([String].self, from: Data(json.utf8))
    }

    /// Columns and indexes of `refs` in three queries, whatever their number:
    /// one resolves the oids, one reads the columns and one the indexes. Each
    /// detail carries the ref it was asked for, and an empty `foreignKeys`,
    /// because the keys of a whole scope come from `foreignKeys(scope:)`. A
    /// table that no longer exists is left out.
    ///
    /// A unique key is read from an index that is valid and has neither a
    /// predicate nor an expression, and only its first `indnkeyatts` columns
    /// are the key: the rest are those of an INCLUDE clause
    /// (https://www.postgresql.org/docs/current/catalog-pg-index.html).
    public func tableDetails(_ refs: [TableRef]) async throws -> [TableDetail] {
        guard !refs.isEmpty else { return [] }
        func resolved(_ ref: TableRef) -> TableRef { TableRef(database: ref.database ?? "public", name: ref.name) }

        let pairs = Set(refs.map(resolved)).map { "(\(dialect.stringLiteral($0.database ?? "")), \(dialect.stringLiteral($0.name)))" }
        let oidRows = try await connection.queryAll(
            """
            SELECT n.nspname, c.relname, c.oid::bigint
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE (n.nspname, c.relname) IN (\(pairs.joined(separator: ", ")))
            """
        ).requiring(columns: 3)
        var oidByRef: [TableRef: Int64] = [:]
        for row in oidRows {
            guard case .text(let schema) = row[0], case .text(let name) = row[1], case .int(let oid) = row[2] else {
                continue
            }
            oidByRef[TableRef(database: schema, name: name)] = oid
        }
        guard !oidByRef.isEmpty else { return [] }
        let oidList = "ARRAY[" + oidByRef.values.map(String.init).joined(separator: ", ") + "]::oid[]"

        let columnRows = try await connection.queryAll(
            """
            SELECT a.attrelid::bigint, a.attname,
                   format_type(a.atttypid, a.atttypmod),
                   NOT a.attnotnull,
                   pg_get_expr(d.adbin, d.adrelid),
                   EXISTS (
                       SELECT 1 FROM pg_index i
                       WHERE i.indrelid = a.attrelid AND i.indisprimary AND a.attnum = ANY(i.indkey)
                   )
            FROM pg_attribute a
            LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE a.attrelid = ANY(\(oidList)) AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attrelid, a.attnum
            """
        ).requiring(columns: 6)
        var columnsByOID: [Int64: [ColumnInfo]] = [:]
        for row in columnRows {
            guard case .int(let oid) = row[0], case .text(let name) = row[1], case .text(let type) = row[2] else {
                continue
            }
            let nullable: Bool = if case .bool(let b) = row[3] { b } else { true }
            let pk: Bool = if case .bool(let b) = row[5] { b } else { false }
            columnsByOID[oid, default: []].append(ColumnInfo(
                name: name, declaredType: type, isNullable: nullable,
                defaultValue: row[4].displayString, isPrimaryKey: pk
            ))
        }

        // The last column: whether the index cannot give its rows in the
        // order of its columns. It is read backward for options that are all
        // 3, DESC with NULLS FIRST
        // (https://www.postgresql.org/docs/current/indexes-ordering.html).
        // Besides B-trees only GiST has unique ones, for WITHOUT OVERLAPS
        // (https://www.postgresql.org/docs/current/sql-createtable.html).
        let indexRows = try await connection.queryAll(
            """
            SELECT i.indrelid::bigint, ic.relname, i.indisunique,
                   array_to_string(ARRAY(
                       SELECT a.attname FROM unnest(i.indkey) WITH ORDINALITY k(attnum, ord)
                       JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
                       ORDER BY k.ord
                   ), ','),
                   CASE WHEN i.indisunique AND i.indisvalid AND i.indpred IS NULL AND i.indexprs IS NULL
                        THEN \(Self.columnNames("i.indkey", of: "i.indrelid", first: "i.indnkeyatts")) END,
                   EXISTS (SELECT 1 FROM pg_am m WHERE m.oid = ic.relam AND m.amname = 'gist')
                   OR (EXISTS (SELECT 1 FROM unnest(i.indoption) o(bits) WHERE o.bits <> 0)
                       AND EXISTS (SELECT 1 FROM unnest(i.indoption) o(bits) WHERE o.bits <> 3))
                   OR EXISTS (SELECT 1 FROM unnest(i.indclass) k(id) JOIN pg_opclass o ON o.oid = k.id WHERE NOT o.opcdefault)
                   OR EXISTS (SELECT 1 FROM unnest(i.indkey, i.indcollation) k(attnum, sorting)
                              JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
                              WHERE k.sorting NOT IN (0, a.attcollation))
            FROM pg_index i
            JOIN pg_class ic ON ic.oid = i.indexrelid
            WHERE i.indrelid = ANY(\(oidList))
            ORDER BY i.indrelid, ic.relname
            """
        ).requiring(columns: 6)
        var indexesByOID: [Int64: [IndexInfo]] = [:]
        var uniqueKeysByOID: [Int64: [UniqueKey]] = [:]
        for row in indexRows {
            guard case .int(let oid) = row[0], case .text(let name) = row[1] else { continue }
            let unique: Bool = if case .bool(let b) = row[2] { b } else { false }
            let columns: [String] = if case .text(let joined) = row[3] {
                joined.split(separator: ",").map(String.init)
            } else { [] }
            indexesByOID[oid, default: []].append(IndexInfo(name: name, isUnique: unique, columns: columns))
            if let key = try Self.names(row[4]) {
                uniqueKeysByOID[oid, default: []].append(UniqueKey(name: name, columns: key, isUnordered: row[5] == .bool(true)))
            }
        }

        var seen = Set<TableRef>()
        return refs.compactMap { ref in
            let key = resolved(ref)
            guard let oid = oidByRef[key], seen.insert(key).inserted else { return nil }
            return TableDetail(
                ref: ref, columns: columnsByOID[oid] ?? [], indexes: indexesByOID[oid] ?? [], foreignKeys: [],
                uniqueKeys: uniqueKeysByOID[oid] ?? []
            )
        }
    }

    /// SQL condition on the schema name `column` for `scope`. The system
    /// schemas, and the per-session temporary ones, are never part of
    /// `allUserSchemas`; the underscores of the temporary prefixes are
    /// escaped so a schema such as `pgxtemp1` is not mistaken for one.
    static func scopeFilter(_ scope: SchemaScope, namespace column: String = "n.nspname") -> String {
        switch scope {
        case .allUserSchemas:
            return """
                \(column) NOT IN ('pg_catalog', 'information_schema', 'pg_toast') \
                AND \(column) NOT LIKE 'pg!_temp!_%' ESCAPE '!' \
                AND \(column) NOT LIKE 'pg!_toast!_temp!_%' ESCAPE '!'
                """
        case .schemas(let names):
            guard !names.isEmpty else { return "FALSE" }
            return "\(column) IN (" + names.map { PostgresDialect().stringLiteral($0) }.joined(separator: ", ") + ")"
        }
    }
}

extension PostgresDriverConnection: TableSizeExpressing {
    /// `pg_total_relation_size` has the table with its indexes and TOAST. A
    /// partitioned table has no storage of its own
    /// (https://www.postgresql.org/docs/current/ddl-partitioning.html), so its
    /// size is that of its partitions together, at any depth. They are found
    /// through `pg_inherits`, since `pg_partition_tree` came with version 12
    /// and partitioned tables with 10. The children of an ordinary table are
    /// tables of their own and are not counted.
    ///
    /// The rows are `reltuples`. It is -1 for a table that was never analyzed,
    /// 0 before version 14, and that of a partitioned table is not kept up to
    /// date (https://www.postgresql.org/docs/current/catalog-pg-class.html). A
    /// 0 beside `relpages` is the estimate of an analyzed table.
    ///
    /// `objectID` is asked for apart from the catalogs, whose columns it could
    /// be taken for beside them.
    public nonisolated func tableSizeSQL(of objectID: String, in catalog: String) -> (rows: String, bytes: String) {
        let rows = """
            (SELECT CASE WHEN t.relkind = 'r' AND (t.reltuples > 0 OR (t.reltuples = 0 AND t.relpages > 0) OR pg_relation_size(t.oid) = 0)
                         THEN GREATEST(t.reltuples, 0)::bigint END
             FROM (SELECT (\(objectID))::oid AS id) one JOIN \(catalog).pg_class t ON t.oid = one.id)
            """
        let bytes = """
            (WITH RECURSIVE parts(id) AS (
                 SELECT (\(objectID))::oid
                 UNION ALL
                 SELECT i.inhrelid FROM parts p JOIN \(catalog).pg_class t ON t.oid = p.id AND t.relkind = 'p'
                 JOIN \(catalog).pg_inherits i ON i.inhparent = p.id
             ) SELECT sum(pg_total_relation_size(id))::bigint FROM parts)
            """
        return (rows, bytes)
    }
}
