import BerryDriverKit
import Foundation

/// Introspection via `sys.objects`/`sys.columns`/`sys.indexes`
/// For SQL Server, `SchemaObject`'s `database`
/// field means SCHEMA (namespace, e.g. `dbo`) — same convention
/// `PostgresIntrospector` uses for Postgres schemas.
public struct SQLServerIntrospector: ValueTypeReading, CheckConditionReading, TableTriggerReading {
    let connection: SQLServerConnection
    /// The database to read; nil reads the current one, whichever it is.
    var database: String?
    private let dialect = SQLServerDialect()

    private func queryAll(_ sql: String) async throws -> [[BerryValue]] {
        try await connection.readCatalog(sql, in: database)
    }

    private static let systemDatabases = ["master", "tempdb", "model", "msdb"]

    /// The databases this account can use. `HAS_DBACCESS` is documented for a
    /// server and a managed instance
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/has-dbaccess-transact-sql).
    /// Azure SQL Database, edition 5, lists in a user database only that one
    /// and `master`
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-databases-transact-sql),
    /// so nothing is left out there.
    public func databases() async throws -> [DatabaseInfo] {
        let rows = try await queryAll(
            """
            SELECT name FROM sys.databases
            WHERE HAS_DBACCESS(name) = 1 OR CAST(SERVERPROPERTY('EngineEdition') AS int) = 5
            ORDER BY name
            """
        ).requiring(columns: 1)
        return rows.compactMap { row in
            guard case .text(let name) = row[0] else { return nil }
            return DatabaseInfo(name: name, isSystem: Self.systemDatabases.contains(name))
        }
    }

    public func objects(in database: String?) async throws -> [SchemaObject] {
        let schema = database ?? "dbo"

        let objRows = try await queryAll(
            """
            SELECT s.name, o.name, o.type
            FROM sys.objects o
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE o.type IN ('U', 'V') AND s.name = \(dialect.stringLiteral(schema))
            ORDER BY o.type, o.name
            """
        ).requiring(columns: 3)
        var result: [SchemaObject] = objRows.compactMap { row in
            guard case .text(let schemaName) = row[0],
                  case .text(let name) = row[1],
                  case .text(let kind) = row[2] else { return nil }
            let objectKind: SchemaObjectKind = kind.trimmingCharacters(in: .whitespaces) == "V" ? .view : .table
            return SchemaObject(kind: objectKind, name: name, database: schemaName)
        }

 // Functions & procedures. type: 'P' = procedure, 'FN'/'TF'/'IF' = functions.
        let routineRows = try await queryAll(
            """
            SELECT s.name, o.name, o.type
            FROM sys.objects o
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE o.type IN ('P', 'FN', 'TF', 'IF') AND s.name = \(dialect.stringLiteral(schema))
            ORDER BY o.name
            """
        ).requiring(columns: 3)
        result += routineRows.compactMap { row in
            guard case .text(let schemaName) = row[0],
                  case .text(let name) = row[1],
                  case .text(let kind) = row[2] else { return nil }
            let trimmedKind = kind.trimmingCharacters(in: .whitespaces)
            return SchemaObject(kind: trimmedKind == "P" ? .procedure : .function, name: name, database: schemaName)
        }

 // Triggers.
        let triggerRows = try await queryAll(
            """
            SELECT s.name, tr.name
            FROM sys.triggers tr
            JOIN sys.objects o ON o.object_id = tr.parent_id
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE s.name = \(dialect.stringLiteral(schema))
            ORDER BY tr.name
            """
        ).requiring(columns: 2)
        result += triggerRows.compactMap { row in
            guard case .text(let schemaName) = row[0], case .text(let name) = row[1] else { return nil }
            return SchemaObject(kind: .trigger, name: name, database: schemaName)
        }

        return result
    }

    /// The argument of OBJECT_ID, with each part quoted: a dot in a bare
    /// name splits it into a schema and a table that do not exist, and the
    /// catalog reads then return no rows instead of an error
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/object-id-transact-sql).
    func objectName(schema: String, name: String) -> String {
        dialect.stringLiteral("\(dialect.quoteIdentifier(schema)).\(dialect.quoteIdentifier(name))")
    }

    public func triggers(of table: TableRef) async throws -> [TableTrigger] {
        TableTrigger.reading(try await queryAll(
            """
            SELECT t.name, e.type_desc
            FROM sys.triggers t
            JOIN sys.trigger_events e ON e.object_id = t.object_id
            WHERE t.parent_id = OBJECT_ID(\(objectName(schema: table.database ?? "dbo", name: table.name))) AND t.is_disabled = 0
            """
        ))
    }

    /// The right without which the catalog leaves out objects and texts.
    static let viewDefinition = "VIEW DEFINITION"

    /// Whether the login has it on the whole database.
    func mayViewDefinitions() async throws -> Bool {
        try await queryAll("SELECT HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', '\(Self.viewDefinition)')").first?.integer(0) == 1
    }

    /// The catalog leaves out what a login has no permission on
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/metadata-visibility-configuration).
    ///
    /// The rest came with SQL Server 2016. A period column takes no value
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/tables/temporal-tables),
    /// and an account without UNMASK reads a masked one in another form
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/dynamic-data-masking).
    /// The filter of a security policy applies to every account
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/row-level-security).
    public func rowLimits(of table: TableRef, followedBy others: [TableRef]) async throws -> RowLimits {
        var limits = RowLimits()
        guard try await mayViewDefinitions() else {
            limits.missingPermission = Self.viewDefinition
            return limits
        }
        guard try await queryAll("SELECT OBJECT_ID('sys.masked_columns')").first?.first?.isNull == false else { return limits }
        let id = "OBJECT_ID(\(objectName(schema: table.database ?? "dbo", name: table.name)))"
        let rows = try await queryAll(
            """
            SELECT 'period', c.name FROM sys.columns c WHERE c.object_id = \(id) AND c.generated_always_type <> 0
            UNION ALL
            SELECT 'mask', c.name FROM sys.masked_columns c
            WHERE c.object_id = \(id) AND c.is_masked = 1 AND COALESCE(HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'UNMASK'), 0) = 0
            """
        )
        for row in rows {
            guard let kind = row.text(0), let name = row.text(1) else { continue }
            if kind == "period" { limits.refusedColumns.insert(name) } else { limits.maskedColumns.insert(name) }
        }
        let tables = [table] + others
        let ids = tables.enumerated().map { index, table in
            "(\(index), OBJECT_ID(\(objectName(schema: table.database ?? "dbo", name: table.name))))"
        }
        let filtered = try await queryAll(
            """
            SELECT v.place FROM (VALUES \(ids.joined(separator: ", "))) AS v(place, id)
            WHERE EXISTS (
                SELECT 1 FROM sys.security_predicates p JOIN sys.security_policies s ON s.object_id = p.object_id
                WHERE p.target_object_id = v.id AND p.predicate_type_desc = 'FILTER' AND s.is_enabled = 1
            )
            """
        )
        limits.filteredTables = Set(filtered.compactMap { $0.item(0, of: tables) })
        return limits
    }

    /// The base type of an alias type, and the digits a type keeps, which
    /// `tableDetail` does not name. A column whose base type has no name is
    /// left out.
    public func valueTypes(in table: TableRef) async throws -> [String: ColumnValueType] {
        let rows = try await queryAll(
            """
            SELECT c.name, TYPE_NAME(c.system_type_id) + CASE
                       WHEN TYPE_NAME(c.system_type_id) IN ('decimal', 'numeric') THEN CONCAT('(', c.precision, ',', c.scale, ')')
                       WHEN TYPE_NAME(c.system_type_id) IN ('time', 'datetime2', 'datetimeoffset') THEN CONCAT('(', c.scale, ')')
                       ELSE '' END
            FROM sys.columns c
            WHERE c.object_id = OBJECT_ID(\(objectName(schema: table.database ?? "dbo", name: table.name)))
            """
        ).requiring(columns: 2)
        var types: [String: ColumnValueType] = [:]
        for row in rows {
            guard case .text(let column) = row[0], case .text(let type) = row[1] else { continue }
            types[column] = ColumnValueType(name: type)
        }
        return types
    }

    /// `is_not_trusted` is not asked for: such a check did not look at the rows
    /// before it, and new values are held to it all the same.
    public func checkConditions(of table: TableRef) async throws -> [TableCheck] {
        try await queryAll(
            """
            SELECT k.definition, k.is_disabled FROM sys.check_constraints k
            WHERE k.parent_object_id = OBJECT_ID(\(objectName(schema: table.database ?? "dbo", name: table.name))) ORDER BY k.name
            """
        ).requiring(columns: 2).map { TableCheck(name: nil, condition: $0.text(0), extras: $0.flag(1) ? ["NOCHECK CONSTRAINT"] : []) }
    }

    public func tableDetail(_ ref: TableRef) async throws -> TableDetail {
        let schema = ref.database ?? "dbo"
        let qualifiedLiteral = objectName(schema: schema, name: ref.name)

        let columnRows = try await queryAll(
            """
            SELECT c.name, TYPE_NAME(c.user_type_id), c.is_nullable,
                   OBJECT_DEFINITION(c.default_object_id),
                   CASE WHEN pk.column_id IS NOT NULL THEN 1 ELSE 0 END, \(Self.typeColumns)
            FROM sys.columns c
            JOIN sys.types t ON t.user_type_id = c.user_type_id
            LEFT JOIN (
                SELECT ic.column_id, ic.object_id
                FROM sys.index_columns ic
                JOIN sys.indexes i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
                WHERE i.is_primary_key = 1
            ) pk ON pk.object_id = c.object_id AND pk.column_id = c.column_id
            WHERE c.object_id = OBJECT_ID(\(qualifiedLiteral))
            ORDER BY c.column_id
            """
        ).requiring(columns: 10)
        let hasVectors = columnRows.contains { $0.text(1) == Self.vector }
        let vectors = try await hasVectors ? vectorTypes("c.object_id = OBJECT_ID(\(qualifiedLiteral))") : [:]
        let columns: [ColumnInfo] = columnRows.compactMap { row in
            guard case .text(let name) = row[0], case .text(let type) = row[1] else { return nil }
            let vector = vectors.values.first?[name]
            let nullable: Bool = if case .bool(let b) = row[2] { b } else { true }
            let defaultValue = row[3].displayString
            let pk: Bool = if case .int(let n) = row[4] { n != 0 } else { false }
            return ColumnInfo(
                name: name, declaredType: type, isNullable: nullable,
                defaultValue: defaultValue, isPrimaryKey: pk, exactType: vector ?? Self.exactType(type, row, from: 5)
            )
        }

        let indexRows = try await queryAll(
            """
            SELECT i.name, i.is_unique,
                   STUFF((
                       SELECT ',' + c.name
                       FROM sys.index_columns ic
                       JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                       WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id
                       ORDER BY ic.key_ordinal
                       FOR XML PATH('')
                   ), 1, 1, '')
            FROM sys.indexes i
            WHERE i.object_id = OBJECT_ID(\(qualifiedLiteral)) AND i.name IS NOT NULL
            ORDER BY i.name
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

        let fkRows = try await queryAll(
            """
            SELECT pc.name, rs.name, rt.name, rc.name,
                   CAST(fk.delete_referential_action AS INT), CAST(fk.update_referential_action AS INT)
            FROM sys.foreign_key_columns fkc
            JOIN sys.foreign_keys fk ON fk.object_id = fkc.constraint_object_id
            JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
            JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
            JOIN sys.tables rt ON rt.object_id = fkc.referenced_object_id
            JOIN sys.schemas rs ON rs.schema_id = rt.schema_id
            WHERE fkc.parent_object_id = OBJECT_ID(\(qualifiedLiteral))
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

    /// What `exactType` reads, of `sys.columns c` and `sys.types t`.
    private static let typeColumns = """
        CONVERT(int, c.max_length), CONVERT(int, c.precision), CONVERT(int, c.scale), t.is_user_defined, SCHEMA_NAME(t.schema_id)
        """

    /// The type as CREATE TABLE writes it, from the values of `typeColumns`
    /// that begin at `start`.
    private static func exactType(_ name: String, _ row: [BerryValue], from start: Int) -> String {
        if row.flag(start + 3) { return SQLServerCatalog.qualified(row.text(start + 4) ?? "dbo", name) }
        return SQLServerCatalogReader.typeText(
            name, length: row.integer(start) ?? 0, precision: row.integer(start + 1) ?? 0, scale: row.integer(start + 2) ?? 0
        )
    }

    private static let vector = "vector"

    /// The types of the vector columns by object and name. The columns of the
    /// catalog that have them came with the type, so a server without it would
    /// refuse a query that names them
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-columns-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/data-types/vector-data-type).
    private func vectorTypes(_ condition: String) async throws -> [Int64: [String: String]] {
        let rows = try await queryAll(
            """
            SELECT c.object_id, c.name, CONVERT(int, c.vector_dimensions), CONVERT(int, c.vector_base_type)
            FROM sys.columns c WHERE c.vector_dimensions IS NOT NULL AND \(condition)
            """
        )
        var types: [Int64: [String: String]] = [:]
        for row in rows {
            guard let object = row.integer(0), let name = row.text(1), let dimensions = row.integer(2) else { continue }
            types[object, default: [:]][name] = row.integer(3) == 1 ? "vector(\(dimensions), float16)" : "vector(\(dimensions))"
        }
        return types
    }

    /// https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-foreign-keys-transact-sql
    private static func foreignKeyAction(_ code: BerryValue) -> ForeignKeyAction? {
        switch code {
        case .int(0): .noAction
        case .int(1): .cascade
        case .int(2): .setNull
        case .int(3): .setDefault
        default: nil
        }
    }

    /// The rows and the size of `SQLServerConnection.tableSizeSQL`, and the
    /// comment that `sp_addextendedproperty` set as `MS_Description`. No row
    /// is read.
    ///
    /// The server calls the row count approximate and gives no time for it
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-partitions-transact-sql).
    /// The time of `STATS_DATE` is that of the statistics for the optimizer,
    /// which this number does not come from
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/stats-date-transact-sql).
    public func tableStats(_ ref: TableRef) async throws -> TableStats {
        let object = "OBJECT_ID(\(objectName(schema: ref.database ?? "dbo", name: ref.name)))"
        let size = connection.tableSizeSQL(of: object, in: "sys")
        let rows = try await queryAll(
            """
            SELECT
                \(size.rows),
                \(size.bytes),
                (SELECT CAST(value AS NVARCHAR(MAX)) FROM sys.extended_properties
                 WHERE major_id = \(object) AND minor_id = 0 AND name = 'MS_Description')
            """
        ).requiring(columns: 3)
        guard let row = rows.first else {
            return TableStats(estimatedRowCount: nil, sizeBytes: nil, engine: nil, comment: nil)
        }
        let rowCount: Int64? = if case .int(let n) = row[0] { n } else { nil }
        let sizeBytes: Int64? = if case .int(let n) = row[1] { n } else { nil }
        let comment: String? = if case .text(let c) = row[2] { c } else { nil }
        return TableStats(
            estimatedRowCount: rowCount, sizeBytes: sizeBytes, engine: nil, comment: comment,
            rowEvidence: Evidence(count: .estimate, source: .statistics(.approximate))
        )
    }

    public func ddl(of object: SchemaObject) async throws -> String {
        let schema = object.database ?? "dbo"
        switch object.kind {
        case .view, .function, .procedure, .trigger:
            // The catalog reader compares the length of the text with the
            // one it has on the server, which cuts a long value silently.
            let module = try await table(TableRef(database: schema, name: object.name)).object
            guard let definition = module.definition else {
                throw DriverError.queryFailed(message: "Cannot fetch definition for \(object.name)", code: nil)
            }
            return definition
        default:
            let (catalog, table) = try await table(TableRef(database: schema, name: object.name))
            return catalog.text(of: table)
        }
    }

    // MARK: - Bulk introspection

    public var bulkIntrospection: Bool { true }

    /// The catalog's own change dates, read in one query: the largest
    /// `modify_date` and the count of the tables and views in `scope`, and a
    /// checksum over every object's id and date. `modify_date` moves on
    /// `ALTER` and when an index on a table or view is created or altered
    /// (https://learn.microsoft.com/sql/relational-databases/system-catalog-views/sys-objects-transact-sql).
    /// Verified against SQL Server 2022 (mcr.microsoft.com/mssql/server:2022-latest,
    /// 16.0.4295.3): the table's date moved for ADD COLUMN, ALTER COLUMN
    /// (type and nullability), DROP COLUMN, renaming a column or the table,
    /// adding and dropping a default constraint, binding and unbinding a
    /// default with `sp_bindefault` and `sp_unbindefault`, adding a check,
    /// adding a unique constraint, adding and dropping a primary key or a
    /// foreign key (the referenced table's date moves too), creating,
    /// disabling, renaming and dropping an index, including a unique one. A
    /// view's date moved for ALTER VIEW and for `sp_refreshview`, which
    /// changes the view's columns after its base table changed; until then the
    /// view keeps the columns it had and its date stays. A read made right
    /// after the statement already showed the new value, with no lag. Inserts,
    /// `TRUNCATE`, `UPDATE STATISTICS` and `CREATE STATISTICS` left it alone.
    /// `sp_recompile`, `sp_refreshview` on an unchanged view and
    /// `ALTER INDEX ... REBUILD` move it without changing a definition, which
    /// costs one re-read and misses nothing. The date is a `datetime`, so two
    /// changes less than about 3 ms apart share one; a harvest cannot fall
    /// between them.
    ///
    /// The dates are readings of the server's clock. After the clock is set
    /// back, a change can carry a date below the current maximum, so the
    /// maximum alone would report an unchanged catalog; the checksum moves
    /// with any single object's date, up to a hash collision, and the count
    /// covers drops.
    ///
    /// Checks and foreign keys are counted and summed up on their own, with
    /// whether they are disabled or not trusted, so that dropping one or
    /// switching it off moves the token whatever that does to the table's
    /// date.
    public func schemaVersionToken(scope: SchemaScope) async throws -> String? {
        let rows = try await queryAll(
            """
            SELECT ISNULL(CONVERT(varchar(30), MAX(o.modify_date), 126), ''), COUNT(*),
                   ISNULL(CHECKSUM_AGG(CHECKSUM(o.object_id, o.modify_date)), 0),
                   (
                       SELECT CONCAT(COUNT(*), ':', CHECKSUM_AGG(CHECKSUM(k.object_id, k.modify_date, k.is_disabled, k.is_not_trusted)))
                       FROM (
                           SELECT schema_id, object_id, modify_date, is_disabled, is_not_trusted FROM sys.check_constraints
                           UNION ALL SELECT schema_id, object_id, modify_date, is_disabled, is_not_trusted FROM sys.foreign_keys
                       ) k
                       JOIN sys.schemas ks ON ks.schema_id = k.schema_id
                       WHERE \(Self.scopeFilter(scope, schemaColumn: "ks.name"))
                   )
            FROM sys.objects o
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE o.type IN ('U', 'V') AND \(Self.scopeFilter(scope, schemaColumn: "s.name"))
            """
        ).requiring(columns: 4)
        guard let row = rows.first,
              case .text(let latest) = row[0],
              case .int(let count) = row[1],
              case .int(let checksum) = row[2],
              case .text(let constraints) = row[3] else { return nil }
        return "\(latest):\(count):\(checksum):\(constraints)"
    }

    /// The fingerprint is the object's `modify_date` to the millisecond, so it
    /// moves for exactly the changes that `schemaVersionToken` lists as moving
    /// the date, and not for the row changes it lists as leaving it alone. Of
    /// what the details carry, that list covers column changes, defaults of
    /// both kinds, keys and indexes with their names, and the columns of a
    /// view after `ALTER VIEW` or `sp_refreshview`; a change not on that list
    /// has not been measured.
    public func objectSummaries(scope: SchemaScope) async throws -> [SchemaObjectSummary] {
        let rows = try await queryAll(
            """
            SELECT s.name, o.name, o.type, CONVERT(varchar(30), o.modify_date, 126)
            FROM sys.objects o
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE o.type IN ('U', 'V') AND \(Self.scopeFilter(scope, schemaColumn: "s.name"))
            ORDER BY s.name, o.name
            """
        ).requiring(columns: 4)
        return rows.compactMap { row in
            guard case .text(let schema) = row[0],
                  case .text(let name) = row[1],
                  case .text(let type) = row[2] else { return nil }
            let fingerprint: String? = if case .text(let value) = row[3] { value } else { nil }
            return SchemaObjectSummary(
                ref: TableRef(database: schema, name: name),
                kind: type.trimmingCharacters(in: .whitespaces) == "V" ? .view : .table,
                fingerprint: fingerprint
            )
        }
    }

    /// One element per column pair, in the key's own column order, for keys
    /// whose own table is in scope; the referenced table may lie in any schema.
    public func foreignKeys(scope: SchemaScope) async throws -> [ForeignKeyRelation] {
        let rows = try await queryAll(
            """
            SELECT ss.name, so.name, sc.name, rs.name, ro.name, rc.name, fk.name
            FROM sys.foreign_key_columns fkc
            JOIN sys.foreign_keys fk ON fk.object_id = fkc.constraint_object_id
            JOIN sys.objects so ON so.object_id = fkc.parent_object_id
            JOIN sys.schemas ss ON ss.schema_id = so.schema_id
            JOIN sys.columns sc ON sc.object_id = fkc.parent_object_id AND sc.column_id = fkc.parent_column_id
            JOIN sys.objects ro ON ro.object_id = fkc.referenced_object_id
            JOIN sys.schemas rs ON rs.schema_id = ro.schema_id
            JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
            WHERE \(Self.scopeFilter(scope, schemaColumn: "ss.name"))
            ORDER BY ss.name, so.name, fk.name, fkc.constraint_column_id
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

    /// What a name in a definition stands for, of a row `d` with the columns
    /// `referenced_*` of `sys.sql_expression_dependencies`. A synonym `y`
    /// stands for the object it names, whose parts are in `n`. `o` is the
    /// object of this database. An object of another one has no row in `o`,
    /// and its database is in `n`. Indented to go into a subquery.
    static let namedObject = """
        LEFT JOIN sys.synonyms y ON y.object_id = d.referenced_id
            CROSS APPLY (
                SELECT NULLIF(CASE WHEN y.object_id IS NULL THEN d.referenced_database_name
                                   ELSE PARSENAME(y.base_object_name, 3) END, DB_NAME()) AS database_name,
                       CASE WHEN y.object_id IS NULL THEN d.referenced_schema_name
                            ELSE PARSENAME(y.base_object_name, 2) END AS schema_name,
                       CASE WHEN y.object_id IS NULL THEN d.referenced_entity_name
                            ELSE PARSENAME(y.base_object_name, 1) END AS entity_name
            ) n
            LEFT JOIN sys.objects o ON n.database_name IS NULL AND o.object_id = ISNULL(
                CASE WHEN y.object_id IS NULL THEN d.referenced_id END,
                OBJECT_ID(ISNULL(QUOTENAME(n.schema_name) + '.', '') + QUOTENAME(n.entity_name))
            )
        """

    /// SQL Server records the names a view uses. Only an account with
    /// `VIEW DEFINITION` on the database sees them all, so any other gets no
    /// view at all
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-sql-expression-dependencies-transact-sql).
    /// A synonym stands for the object it names. An object of another
    /// database has no id here, and its schema is given as
    /// `database.schema`, which no schema of this database is called.
    /// Functions are left out.
    public func viewSources(scope: SchemaScope) async throws -> [ViewSources] {
        let rows = try await queryAll(
            """
            SELECT DISTINCT vs.name, v.name, s.source_schema, s.source_name
            FROM sys.views v
            JOIN sys.schemas vs ON vs.schema_id = v.schema_id
            LEFT JOIN (
                SELECT d.referencing_id,
                       CASE WHEN o.object_id IS NOT NULL THEN SCHEMA_NAME(o.schema_id)
                            ELSE ISNULL(n.database_name + '.', '') + ISNULL(n.schema_name, 'dbo') END AS source_schema,
                       ISNULL(o.name, n.entity_name) AS source_name, o.type
                FROM sys.sql_expression_dependencies d
                \(Self.namedObject)
                WHERE d.referencing_class = 1 AND d.referenced_class = 1
            ) s ON s.referencing_id = v.object_id AND (s.type IS NULL OR s.type IN ('U', 'V'))
            WHERE HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'VIEW DEFINITION') = 1
                AND \(Self.scopeFilter(scope, schemaColumn: "vs.name"))
            """
        )
        return ViewSources.grouped(rows.compactMap { row in
            guard let schema = row.text(0), let name = row.text(1) else { return nil }
            return (TableRef(database: schema, name: name), row.text(3).map { TableRef(database: row.text(2), name: $0) })
        })
    }

    /// The keys that a table has and those that point at it are looked up one
    /// after the other, and the rest is joined to them. Written as an OR of
    /// the two sides, or as `object_id IN (...)`, SQL Server 2025 read every
    /// key of the database for one table: more than 100 ms with 5,000 tables,
    /// against 19 ms in this form.
    ///
    /// The catalog shows a key to a login with a permission on the table it
    /// belongs to. When the login has none on the parent, the key is there
    /// and the parent's name and columns are not, so the parent is reported
    /// as unknown rather than the key left out. A key that points at a table
    /// from one the login may not see is missing without a sign that it is
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/metadata-visibility-configuration).
    ///
    /// A key added WITH NOCHECK, or switched on again without a check, is
    /// "not trusted"
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-foreign-keys-transact-sql).
    public func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
        var source = "sys.foreign_keys fk", condition = "1 = 1"
        switch reach {
        case .touching(let refs):
            guard !refs.isEmpty else { return [] }
            source = """
                (
                    SELECT o.object_id FROM sys.foreign_keys o WHERE o.parent_object_id IN (\(objectIDs(of: refs)))
                    UNION
                    SELECT i.object_id FROM sys.foreign_keys i WHERE i.referenced_object_id IN (\(objectIDs(of: refs)))
                ) asked
                JOIN sys.foreign_keys fk ON fk.object_id = asked.object_id
                """
        case .from(let refs):
            guard !refs.isEmpty else { return [] }
            condition = "fk.parent_object_id IN (\(objectIDs(of: refs)))"
        case .inScope(let scope):
            condition = Self.scopeFilter(scope, schemaColumn: "ss.name")
        }
        let rows = try await queryAll(
            """
            SELECT fk.object_id, fk.name, ss.name, so.name, sc.name, rs.name, ro.name, rc.name,
                   CAST(fk.delete_referential_action AS INT), CAST(fk.update_referential_action AS INT),
                   fk.is_disabled, fk.is_not_trusted, CASE WHEN fk.is_not_for_replication = 1 THEN 'NOT FOR REPLICATION' END
            FROM \(source)
            JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
            JOIN sys.objects so ON so.object_id = fk.parent_object_id
            JOIN sys.schemas ss ON ss.schema_id = so.schema_id
            JOIN sys.columns sc ON sc.object_id = fkc.parent_object_id AND sc.column_id = fkc.parent_column_id
            LEFT JOIN sys.objects ro ON ro.object_id = fk.referenced_object_id
            LEFT JOIN sys.schemas rs ON rs.schema_id = ro.schema_id
            LEFT JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
            WHERE \(condition)
            ORDER BY ss.name, so.name, fk.name, fk.object_id, fkc.constraint_column_id
            """
        ).requiring(columns: 13)
        var keys: [ForeignKeyConstraint] = []
        var pairs: [ForeignKeyConstraint.Pair] = []
        for (index, row) in rows.enumerated() {
            guard let id = row.integer(0), let name = row.text(1), let schema = row.text(2), let table = row.text(3),
                  let column = row.text(4) else { continue }
            pairs.append(.init(column: column, referencedColumn: row.text(7)))
            if rows.indices.contains(index + 1), rows[index + 1].integer(0) == id { continue }
            keys.append(ForeignKeyConstraint(
                source: TableRef(database: schema, name: table),
                target: row.text(6).map { TableRef(database: row.text(5), name: $0) } ?? ForeignKeyConstraint.unknownTarget,
                name: name, ordinal: 0, pairs: pairs,
                onDelete: Self.foreignKeyAction(row[8]), onUpdate: Self.foreignKeyAction(row[9]),
                isEnforced: !row.flag(10), isValidated: !row.flag(11), attributes: row.text(12)
            ))
            pairs = []
        }
        return keys
    }

    /// The ids as calls of `OBJECT_ID` and not as a query for them, which
    /// made the statement several times slower for one table of 5,000. A
    /// table the login may not see is NULL and matches no key.
    private func objectIDs(of refs: [TableRef]) -> String {
        refs.map { "OBJECT_ID(\(objectName(schema: $0.database ?? "dbo", name: $0.name)), N'U')" }
            .joined(separator: ", ")
    }

    /// Columns and indexes of `refs` in three queries, whatever their number:
    /// one resolves the schema and table names to object ids, the others read
    /// the columns and the indexes by id. A ref without a schema means `dbo`,
    /// as in `tableDetail`. Each detail carries the ref it was asked for, and
    /// an empty `foreignKeys`, because the keys of a whole scope come from
    /// `foreignKeys(scope:)`. A table that no longer exists is left out, and so
    /// is a ref spelled in another case than the catalog holds, which the
    /// server's names match but the result cannot be paired back to.
    ///
    /// Everything is read the way `tableDetail` reads it, so the two agree: the
    /// declared type is the bare type name, a default is `OBJECT_DEFINITION` of the
    /// column's default object, and an index lists its columns in
    /// `key_ordinal` order, which puts the columns of an `INCLUDE` clause
    /// (ordinal 0) ahead of the key columns. `OBJECT_DEFINITION` rather than
    /// `sys.default_constraints`, because a default bound with the legacy
    /// `sp_bindefault` has no row there. Verified against SQL Server 2022
    /// (mcr.microsoft.com/mssql/server:2022-latest): such a column reads its
    /// `CREATE DEFAULT` text through `OBJECT_DEFINITION` and NULL through the
    /// view.
    public func tableDetails(_ refs: [TableRef]) async throws -> [TableDetail] {
        guard !refs.isEmpty else { return [] }

        func schemaName(of ref: TableRef) -> String { ref.database ?? "dbo" }
        let predicates = refs.map {
            "(s.name = \(dialect.stringLiteral(schemaName(of: $0))) AND o.name = \(dialect.stringLiteral($0.name)))"
        }
        let idRows = try await queryAll(
            """
            SELECT s.name, o.name, o.object_id
            FROM sys.objects o
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE o.type IN ('U', 'V') AND (\(predicates.joined(separator: " OR ")))
            """
        ).requiring(columns: 3)
        var idsByRef: [TableRef: Int64] = [:]
        for row in idRows {
            guard case .text(let schema) = row[0],
                  case .text(let name) = row[1],
                  case .int(let id) = row[2] else { continue }
            idsByRef[TableRef(database: schema, name: name)] = id
        }
        guard !idsByRef.isEmpty else { return [] }
        // Integers the server returned, so nothing here needs escaping.
        let ids = idsByRef.values.map(String.init).joined(separator: ", ")

        let columnRows = try await queryAll(
            """
            SELECT c.object_id, c.name, t.name, c.is_nullable, OBJECT_DEFINITION(c.default_object_id),
                   CASE WHEN EXISTS (
                       SELECT 1 FROM sys.index_columns ic
                       JOIN sys.indexes i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
                       WHERE i.is_primary_key = 1 AND ic.object_id = c.object_id AND ic.column_id = c.column_id
                   ) THEN 1 ELSE 0 END, \(Self.typeColumns), c.column_id
            FROM sys.columns c
            JOIN sys.types t ON t.user_type_id = c.user_type_id
            WHERE c.object_id IN (\(ids))
            """
        ).requiring(columns: 12)
            // Not by the server, which reserves memory to sort the texts of the
            // defaults (see `textsSQL`): 13 MB for the columns of 600 tables,
            // and 3 MB without the sort (SQL Server 2022 and 2025).
            .sorted { ($0.integer(11) ?? 0) < ($1.integer(11) ?? 0) }
        let hasVectors = columnRows.contains { $0.text(2) == Self.vector }
        let vectors = try await hasVectors ? vectorTypes("c.object_id IN (\(ids))") : [:]
        var columnsById: [Int64: [ColumnInfo]] = [:]
        for row in columnRows {
            guard case .int(let id) = row[0],
                  case .text(let name) = row[1],
                  case .text(let type) = row[2] else { continue }
            let nullable: Bool = if case .bool(let b) = row[3] { b } else { true }
            let primaryKey: Bool = if case .int(let n) = row[5] { n != 0 } else { false }
            columnsById[id, default: []].append(ColumnInfo(
                name: name, declaredType: type, isNullable: nullable,
                defaultValue: row[4].displayString, isPrimaryKey: primaryKey,
                exactType: vectors[id]?[name] ?? Self.exactType(type, row, from: 6)
            ))
        }

        let indexRows = try await queryAll(
            """
            SELECT i.object_id, i.name, i.is_unique, c.name, CAST(ic.key_ordinal AS INT),
                   CASE WHEN i.is_unique = 1 AND i.has_filter = 0 AND i.is_disabled = 0 AND i.is_hypothetical = 0 THEN 1 ELSE 0 END,
                   CAST(ic.is_descending_key AS INT), CASE WHEN i.type IN (1, 2) THEN 1 ELSE 0 END,
                   OBJECTPROPERTY(i.object_id, 'TableIsMemoryOptimized'), CAST(ic.partition_ordinal AS INT)
            FROM sys.indexes i
            JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
            JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
            WHERE i.object_id IN (\(ids)) AND i.name IS NOT NULL
            ORDER BY i.object_id, i.name, ic.key_ordinal, ic.index_column_id
            """
        ).requiring(columns: 10)
        // One row per index column, so consecutive rows of one index are
        // folded into one `IndexInfo`.
        //
        // A unique index is a key over every row when it has no filter and is
        // neither disabled nor one that only the tuning tools see; the columns
        // of the key are those with an ordinal
        // (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-indexes-transact-sql,
        // https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-index-columns-transact-sql).
        //
        // Types 1 and 2 are B-trees; 7 is a hash index, which has no order.
        // An index of a memory-optimized table is not read backward
        // (https://learn.microsoft.com/en-us/sql/relational-databases/in-memory-oltp/indexes-for-memory-optimized-tables).
        //
        // Each partition of an index is in order by itself. All of them
        // together are only when the first column of the key divides them
        // (https://learn.microsoft.com/en-us/sql/relational-databases/partitions/partitioned-tables-and-indexes).
        var indexesById: [Int64: [IndexInfo]] = [:]
        var uniqueKeysById: [Int64: [UniqueKey]] = [:]
        var pending: (
            id: Int64, name: String, isUnique: Bool, columns: [String], isKey: Bool, keyColumns: [String],
            descending: Set<Bool>, isOneWay: Bool, isTree: Bool, isDivided: Bool
        )?
        func flushPending() {
            guard let index = pending else { return }
            indexesById[index.id, default: []].append(
                IndexInfo(name: index.name, isUnique: index.isUnique, columns: index.columns)
            )
            if index.isKey, !index.keyColumns.isEmpty {
                uniqueKeysById[index.id, default: []].append(UniqueKey(
                    name: index.name, columns: index.keyColumns,
                    isUnordered: !index.isTree || index.isDivided || index.descending.count > 1
                        || (index.isOneWay && index.descending.contains(true))
                ))
            }
            pending = nil
        }
        for row in indexRows {
            guard case .int(let id) = row[0],
                  case .text(let name) = row[1],
                  case .text(let column) = row[3] else { continue }
            if let index = pending, index.id != id || index.name != name { flushPending() }
            if pending == nil {
                let unique: Bool = if case .bool(let b) = row[2] { b } else { false }
                pending = (
                    id: id, name: name, isUnique: unique, columns: [], isKey: row.integer(5) == 1, keyColumns: [],
                    descending: [], isOneWay: row.integer(8) == 1, isTree: row.integer(7) == 1, isDivided: false
                )
            }
            pending?.columns.append(column)
            if let ordinal = row.integer(9), ordinal > 0, row.integer(4) != 1 { pending?.isDivided = true }
            if let ordinal = row.integer(4), ordinal > 0 {
                pending?.keyColumns.append(column)
                pending?.descending.insert(row.integer(6) == 1)
            }
        }
        flushPending()

        var seen = Set<TableRef>()
        return refs.compactMap { ref in
            let key = TableRef(database: schemaName(of: ref), name: ref.name)
            guard let id = idsByRef[key], seen.insert(key).inserted else { return nil }
            return TableDetail(
                ref: ref, columns: columnsById[id] ?? [], indexes: indexesById[id] ?? [], foreignKeys: [],
                uniqueKeys: uniqueKeysById[id] ?? []
            )
        }
    }

    /// SQL condition on the schema name `column` for `scope`. `sys` and
    /// `INFORMATION_SCHEMA` are the server's own schemas and never part of
    /// `allUserSchemas`.
    static func scopeFilter(_ scope: SchemaScope, schemaColumn column: String) -> String {
        switch scope {
        case .allUserSchemas:
            return "\(column) NOT IN ('sys', 'INFORMATION_SCHEMA')"
        case .schemas(let names):
            guard !names.isEmpty else { return "1 = 0" }
            return "\(column) IN (" + names.map(SQLServerDialect().stringLiteral).joined(separator: ", ") + ")"
        }
    }
}

extension SQLServerIntrospector: SchemaNamesReading {
    /// Condition on `sys.schemas` for the schemas that people made. The other
    /// ids are those of the server's own schemas and of the fixed roles' ones,
    /// from sys.schemas of SQL Server 2022.
    static let isMadeSchema = "schema_id BETWEEN 5 AND 16383"

    /// Every database has `guest` and the schemas of the fixed roles, mostly
    /// empty. A table can be in them, and `SchemaScope.allUserSchemas` then
    /// has it.
    static let schemaNamesSQL = """
        SELECT s.name FROM sys.schemas s
        WHERE \(scopeFilter(.allUserSchemas, schemaColumn: "s.name")) AND (
            s.name = 'dbo' OR s.\(isMadeSchema)
            OR EXISTS (SELECT 1 FROM sys.objects o WHERE o.schema_id = s.schema_id AND o.type IN ('U', 'V'))
        )
        ORDER BY s.name
        """

    public func schemaNames() async throws -> [String] {
        try await queryAll(Self.schemaNamesSQL).compactMap { $0.text(0) }
    }
}

extension SQLServerIntrospector: ColumnTypeReading {
    /// The types as `tableDetails` gives them in `exactType`. A pass reads the
    /// rules of every table, and the details only of those that changed.
    public func columnTypes(of refs: [TableRef]) async throws -> [TableRef: [TableRules.Column]] {
        guard !refs.isEmpty else { return [:] }
        let ids = refs.map { "OBJECT_ID(\(objectName(schema: $0.database ?? "dbo", name: $0.name)))" }.joined(separator: ", ")
        let rows = try await queryAll(
            """
            SELECT c.object_id, s.name, o.name, c.name, t.name, \(Self.typeColumns)
            FROM sys.columns c
            JOIN sys.types t ON t.user_type_id = c.user_type_id
            JOIN sys.objects o ON o.object_id = c.object_id
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE c.object_id IN (\(ids)) AND o.type IN ('U', 'V')
            ORDER BY c.object_id, c.column_id
            """
        )
        let hasVectors = rows.contains { $0.text(4) == Self.vector }
        let vectors = try await hasVectors ? vectorTypes("c.object_id IN (\(ids))") : [:]
        var columns: [TableRef: [TableRules.Column]] = [:]
        for row in rows {
            guard let id = row.integer(0), let schema = row.text(1), let table = row.text(2), let name = row.text(3),
                  let type = row.text(4) else { continue }
            let exact = vectors[id]?[name] ?? Self.exactType(type, row, from: 5)
            var column = TableRules.Column(name: name)
            if exact != type { column.exactType = exact }
            columns[TableRef(database: schema, name: table), default: []].append(column)
        }
        var result: [TableRef: [TableRules.Column]] = [:]
        for ref in refs { result[ref] = columns[TableRef(database: ref.database ?? "dbo", name: ref.name)] }
        return result
    }
}

extension SQLServerConnection: AllTableSizesExpressing {
    public nonisolated func tableSizeSQL(of objectID: String, in catalog: String) -> (rows: String, bytes: String) {
        SQLServerTableSizes(version: version).ofOne(objectID, in: catalog)
    }

    public nonisolated func tableSizesSQL(leavingOut objectIDs: [Int64]) -> String {
        SQLServerTableSizes(version: version).ofAll(leavingOut: objectIDs)
    }
}

/// The rows that `sys.partitions` gives and the pages of a table with its
/// indexes, as `pg_total_relation_size` of PostgreSQL has them.
///
/// These views show a table to every account that may use it.
/// `sys.dm_db_partition_stats` has the same numbers and asks for VIEW DATABASE
/// STATE
/// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-db-partition-stats-transact-sql).
/// Compared on SQL Server 2022 and 2025 for a heap, a clustered table with
/// long values, an empty, a partitioned and a columnstore table.
package struct SQLServerTableSizes {
    /// `SQLServerVersionGate.featureVersion`. Without it nobody knows whether
    /// the view of internal partitions is there, and a size could come out too
    /// small, so there is none.
    let version: Int64?

    package init(version: Int64?) { self.version = version }

    /// Long values belong to the partition and other pages to its heap or
    /// tree
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-allocation-units-transact-sql).
    /// What a columnstore index keeps beside its columns is in a view of its
    /// own since SQL Server 2016, version 13
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-internal-partitions-transact-sql).
    private func pagesSQL(_ columns: String, in catalog: String, _ hint: String = "", where condition: String, version: Int64) -> String {
        func parts(_ view: String) -> String {
            "SELECT object_id, index_id, partition_id, hobt_id FROM \(catalog).\(view)\(hint)\(condition)"
        }
        let all = version >= 13 ? parts("partitions") + " UNION ALL " + parts("internal_partitions") : parts("partitions")
        return [("partition_id", "= 2"), ("hobt_id", "<> 2")].map { owner, type in
            """
            SELECT \(columns)
            FROM (\(all)) p JOIN \(catalog).allocation_units au\(hint) ON au.container_id = p.\(owner) AND au.type \(type)
            """
        }.joined(separator: "\nUNION ALL\n")
    }

    /// The tables that have no pages, and 0 would be said of them. They came
    /// with SQL Server 2014, version 12
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-tables-transact-sql).
    private func memoryOptimizedSQL(in catalog: String, _ hint: String = "", version: Int64) -> String? {
        version >= 12 ? "SELECT object_id FROM \(catalog).tables\(hint) WHERE is_memory_optimized = 1" : nil
    }

    /// See `TableSizeExpressing.tableSizeSQL(of:in:)`.
    func ofOne(_ objectID: String, in catalog: String) -> (rows: String, bytes: String) {
        let rows = "(SELECT SUM(rows) FROM \(catalog).partitions WHERE object_id = \(objectID) AND index_id IN (0, 1))"
        guard let version else { return (rows, "NULL") }
        let pages = pagesSQL("au.total_pages AS pages", in: catalog, where: " WHERE object_id = \(objectID)", version: version)
        let bytes = "(SELECT SUM(x.pages) * 8192 FROM (\(pages)) x)"
        guard let inMemory = memoryOptimizedSQL(in: catalog, version: version) else { return (rows, bytes) }
        return (rows, "CASE WHEN \(objectID) NOT IN (\(inMemory)) THEN \(bytes) END")
    }

    /// See `AllTableSizesExpressing.tableSizesSQL(leavingOut:)`.
    ///
    /// A schema change locks the rows of its table in the catalog until its
    /// transaction ends. READPAST leaves such rows out
    /// (https://learn.microsoft.com/en-us/sql/t-sql/queries/hints-transact-sql-table#readpast),
    /// also in catalog views (observed on SQL Server 2019 and 2022), and a size
    /// without them would be too small. NOLOCK sees them, so the rows of both
    /// are counted against each other. No number is taken from it. It does not
    /// see a row that is being deleted, as by DROP INDEX, so nothing may say
    /// that this one is missing.
    ///
    /// The expressions for one table took 44 ms for each in a database with
    /// 5,000 (SQL Server 2022).
    package func ofAll(leavingOut objectIDs: [Int64]) -> String {
        let committed = " WITH (READPAST)", all = " WITH (NOLOCK)"
        // An aggregate over a NULL makes the server send a warning, so what
        // has no number of its own has the highest there is.
        let noNumber = "9223372036854775807"
        let condition = objectIDs.isEmpty ? "" : " WHERE object_id NOT IN (\(objectIDs.map(String.init).joined(separator: ", ")))"
        func parts(_ numbers: String, _ hint: String) -> String {
            "SELECT object_id, index_id, \(numbers) FROM sys.partitions\(hint)\(condition)"
        }
        var sets = [parts("partition_id AS first_id, rows AS n_rows, 0 AS pages, 1 AS seen", committed)]
        if let version {
            sets.append(pagesSQL(
                "p.object_id, p.index_id, \(noNumber), 0, au.total_pages, 1", in: "sys", committed, where: condition, version: version
            ))
        }
        sets.append(parts("\(noNumber), 0, 0, -1", all))
        if let version {
            sets.append(pagesSQL("p.object_id, p.index_id, \(noNumber), 0, 0, -1", in: "sys", all, where: condition, version: version))
        }
        let inMemory = version.flatMap { memoryOptimizedSQL(in: "sys", all, version: $0) }
        let size = version == nil ? "NULL" : inMemory == nil ? "SUM(x.pages) * 8192" : "CASE WHEN m.object_id IS NULL THEN SUM(x.pages) * 8192 END"
        return """
            SELECT x.object_id, x.index_id, MIN(x.first_id) AS partition_id, SUM(x.n_rows) AS n_rows, \(size) AS size_bytes,
                   CASE WHEN SUM(x.seen) = 0 THEN 0 ELSE 1 END AS in_change
            FROM (
            \(sets.joined(separator: "\nUNION ALL\n"))
            ) x\(inMemory.map { " LEFT JOIN (\($0)) m ON m.object_id = x.object_id" } ?? "")
            GROUP BY x.object_id, x.index_id\(inMemory == nil ? "" : ", m.object_id")
            """
    }
}
