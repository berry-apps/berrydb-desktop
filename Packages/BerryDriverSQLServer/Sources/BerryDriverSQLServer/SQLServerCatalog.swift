import BerryDriverKit
import Foundation

/// The catalog of a database as a backup needs it, from the views of
/// https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/object-catalog-views-transact-sql.
/// SQL Server has no function that returns a table's definition, so the
/// statements are put together from these parts.
struct SQLServerCatalog: Sendable {
    struct Object: Sendable {
        var id: Int64
        var schema: String
        var name: String
        /// `sys.objects.type` without the padding.
        var type: String
        /// The table or view of a trigger.
        var parent: Int64 = 0
        var definition: String?
        var usesQuotedIdentifier = true
        var usesANSINulls = true
        var isDisabled = false
        var dataCompression: String?
        /// The server keeps the earlier versions of its rows.
        var isVersioned = false
        /// The partition scheme that holds the rows and the column it goes by,
        /// as CREATE TABLE names them: `ON [by_year] ([at])`.
        var partitioning: String?
        /// Nil for what is no table.
        var kind: TableRules.TableKind?

        var isTable: Bool { type == "U" }
        var isView: Bool { type == "V" }
        var isTrigger: Bool { type == "TR" }
    }

    struct Column: Sendable {
        var object: Int64
        var number: Int64
        var name: String
        /// As it is written in CREATE TABLE.
        var type: String
        /// `sys.types.name` of the built-in type below.
        var baseType: String
        var isNullable = true
        var collation: String?
        /// Seed and increment.
        var identity: String?
        var isNotForReplication = false
        var isSparse = false
        var isRowGUID = false
        var isColumnSet = false
        var computed: String?
        var isPersisted = false
        /// Nil also for a name the server made up.
        var defaultName: String?
        var defaultValue: String?
        /// The name of the constraint, whoever chose it.
        var defaultConstraint: String?
        var hasDefault = false
        /// What ALTER COLUMN would have to repeat and this app does not
        /// write, in the words of T-SQL.
        var otherAttributes: [String] = []

        /// The server makes the value and refuses one.
        var isGenerated: Bool { computed != nil || isColumnSet || baseType == "timestamp" }
    }

    struct IndexColumn: Sendable {
        var name: String
        var isDescending = false
        var isIncluded = false
    }

    struct Index: Sendable {
        var object: Int64
        var name: String
        /// `sys.indexes.type`: 1 clustered, 2 nonclustered, 5 and 6 the same
        /// as columnstore, 7 hash.
        var type: Int64
        var isUnique = false
        /// `PK` or `UQ` for the index of a constraint.
        var constraintType: String?
        /// The server made the name up.
        var isSystemNamed = false
        var filter: String?
        var hasFilter = false
        /// `NAME = value` each.
        var options: [String] = []
        var isDisabled = false
        var columns: [IndexColumn] = []
    }

    struct ForeignKey: Sendable {
        var object: Int64
        var name: String
        var isSystemNamed = false
        var columns: [String]
        var referenced: Int64
        var referencedTable: String
        var referencedColumns: [String]
        /// Of `sys.foreign_keys`, with a space for the underscore.
        var onDelete = "NO ACTION"
        var onUpdate = "NO ACTION"
        var isDisabled = false
        var isNotTrusted = false
        var isNotForReplication = false
    }

    struct Check: Sendable {
        var object: Int64
        var name: String
        var isSystemNamed = false
        var definition: String
        var isDisabled = false
        var isNotTrusted = false
        var isNotForReplication = false
        /// False when the account may not see the condition.
        var isReadable = true
    }

    struct UserType: Sendable {
        var id: Int64
        var schema: String
        var name: String
        /// What an alias type stands for.
        var base: String?
        var isNullable = true
        /// The hidden table of a table type.
        var table: Int64?
    }

    struct Sequence: Sendable {
        var id: Int64
        var schema: String
        var name: String
        var type: String
        var start: String
        var increment: String
        var minimum: String
        var maximum: String
        var isCycling = false
        var isCached = true
        var cacheSize: Int64?
    }

    struct Synonym: Sendable {
        var id: Int64
        var schema: String
        var name: String
        var target: String
    }

    /// An extended property, `MS_Description` for example.
    struct Property: Sendable {
        var name: String
        var value: String
        /// The object it belongs to; nil for the database and for a schema.
        var object: Int64?
        var type: Int64?
        /// Pairs of `@level0type`, `@level0name` and so on.
        var levels: [String]
    }

    /// `object` needs `needed`: `o` and an id of `sys.objects`, or `t` and
    /// one of `sys.types`.
    struct Dependency: Sendable, Hashable {
        var object: String
        var needed: String
        /// False for a constraint, which is added to a table that is there.
        var isForCreation = true
    }

    var schemas: [String] = []
    var objects: [Object] = []
    var columns: [Column] = []
    var indexes: [Index] = []
    var foreignKeys: [ForeignKey] = []
    var checks: [Check] = []
    var unreadableChecks: [Check] = []
    var types: [UserType] = []
    var sequences: [Sequence] = []
    var synonyms: [Synonym] = []
    var properties: [Property] = []
    var dependencies: [Dependency] = []
    /// Parts of an object this app does not write, by the object's id.
    var missingParts: [(object: Int64, leftOut: SchemaDump.LeftOut)] = []
    /// Objects this app does not write.
    var others: [SchemaDump.LeftOut] = []
}

// MARK: - Reading

/// Reads a `SQLServerCatalog` over the user's connection, with queries that
/// only read. The user can have turned CONCAT_NULL_YIELDS_NULL or ANSI_NULLS
/// off there, so that NULL joined to a text is that text and `<>` holds for
/// NULL
/// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-concat-null-yields-null-transact-sql):
/// a query here must not count on either setting.
struct SQLServerCatalogReader: Sendable {
    let connection: SQLServerConnection
    let database: String?
    /// Only what belongs to these objects; nil reads the whole database.
    let objects: [Int64]?
    private let dialect = SQLServerDialect()
    private let version: Int64

    /// Refuses a server of unknown version: what only a newer one has would be
    /// missing in a backup or in the rules of a table, and nothing would say so.
    init(connection: SQLServerConnection, database: String?, objects: [Int64]? = nil) throws {
        guard let version = connection.version else { throw DriverError.incompleteCatalogAnswer }
        self.connection = connection
        self.database = database
        self.objects = objects
        self.version = version
    }

    private func queryAll(_ sql: String) async throws -> [[BerryValue]] {
        try await connection.readCatalog(sql, in: database)
    }

    private func only(_ column: String) -> String {
        objects.map { "\(column) IN (\($0.map(String.init).joined(separator: ", ")))" } ?? "1 = 1"
    }

    /// Objects a user made; those of `sp_MS_marksystemobject` and of
    /// replication are the server's.
    private var tables: String {
        "SELECT o.object_id FROM sys.objects o WHERE o.type IN ('U', 'V', 'TT') AND (o.is_ms_shipped = 0 OR o.type = 'TT') AND \(only("o.object_id"))"
    }

    /// The object, its columns, keys, checks and indexes.
    func table() async throws -> SQLServerCatalog {
        var catalog = SQLServerCatalog()
        let names = try Self.texts(from: await queryAll(textsSQL))
        catalog.objects = try await objects(names)
        catalog.columns = try await columns(names)
        catalog.indexes = try await indexes(names)
        catalog.foreignKeys = try await foreignKeys()
        let found = try await checks(names)
        catalog.checks = found.filter(\.isReadable)
        catalog.unreadableChecks = found.filter { !$0.isReadable }
        catalog.properties = try await properties(names)
        return catalog
    }

    func everything(withOthers: Bool) async throws -> SQLServerCatalog {
        var catalog = try await table()
        catalog.schemas = try await queryAll(
            "SELECT name FROM sys.schemas WHERE \(SQLServerIntrospector.isMadeSchema) ORDER BY name"
        ).compactMap { $0.text(0) }
        catalog.types = try await types()
        catalog.sequences = try await sequences()
        catalog.synonyms = try await queryAll(
            """
            SELECT object_id, SCHEMA_NAME(schema_id), name, base_object_name FROM sys.synonyms
            WHERE is_ms_shipped = 0 ORDER BY SCHEMA_NAME(schema_id), name
            """
        ).compactMap { row in
            guard let id = row.integer(0), let schema = row.text(1), let name = row.text(2), let target = row.text(3) else { return nil }
            return SQLServerCatalog.Synonym(id: id, schema: schema, name: name, target: target)
        }
        catalog.dependencies = try await dependencies()
        catalog.missingParts = try await missingParts()
        if withOthers { catalog.others = try await others() }
        return catalog
    }

    /// The long texts of the catalog, by a key that says what each belongs
    /// to, as the bytes of their UTF-16 and with their length on the server.
    ///
    /// Nothing here may sort or number these values. The server reserves
    /// memory for a sort before it starts, by the number of rows it guesses,
    /// and waits (RESOURCE_SEMAPHORE) while it has too little
    /// (https://learn.microsoft.com/en-us/troubleshoot/sql/database-engine/performance/troubleshoot-memory-grant-issues).
    /// For the texts of eight small tables, cut into numbered pieces and
    /// sorted, SQL Server 2022 and 2025 wanted 216 and 223 MB, got 152 and
    /// 163 MB, the most one query may have on a server with 2 GB, and used
    /// 16 KB. For this query they want 2.5 MB.
    var textsSQL: String {
        """
        SELECT texts.id, DATALENGTH(texts.body), texts.body FROM (
            SELECT 'm' + CONVERT(varchar(12), object_id) AS id, CONVERT(varbinary(max), definition) AS body
            FROM sys.sql_modules WHERE \(only("object_id"))
            UNION ALL
            SELECT 'd' + CONVERT(varchar(12), object_id), CONVERT(varbinary(max), definition)
            FROM sys.default_constraints WHERE \(only("parent_object_id"))
            UNION ALL
            SELECT 'k' + CONVERT(varchar(12), object_id), CONVERT(varbinary(max), definition)
            FROM sys.check_constraints WHERE \(only("parent_object_id"))
            UNION ALL
            SELECT 'c' + CONVERT(varchar(12), object_id) + '.' + CONVERT(varchar(12), column_id), CONVERT(varbinary(max), definition)
            FROM sys.computed_columns WHERE \(only("object_id"))
            UNION ALL
            SELECT 'i' + CONVERT(varchar(12), object_id) + '.' + CONVERT(varchar(12), index_id), CONVERT(varbinary(max), filter_definition)
            FROM sys.indexes WHERE has_filter = 1 AND \(only("object_id"))
        ) texts
        """
    }

    /// The rows of `textsSQL`. The server says nothing when it cuts a value at
    /// the session's TEXTSIZE
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-textsize-transact-sql),
    /// so a text that is not as long as it was there is an error. One the login
    /// may not see is NULL and left out.
    static func texts(from rows: [[BerryValue]]) throws -> [String: String] {
        var texts: [String: String] = [:]
        for row in try rows.requiring(columns: 3) {
            guard let id = row.text(0), let length = row.integer(1) else { continue }
            guard let bytes = row.bytes(2), Int64(bytes.count) == length else { throw DriverError.incompleteCatalogAnswer }
            texts[id] = String(data: bytes, encoding: .utf16LittleEndian)
        }
        return texts
    }

    /// What a table is that has no statement here, as pairs of a name and a
    /// condition on `sys.tables`. A graph table has columns the server
    /// refuses to read
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/graphs/sql-graph-architecture),
    /// and the rows of an external table are somewhere else.
    private var unwrittenTables: [(kind: String, condition: String)] {
        (version >= 13 ? [("external table", "s.is_external = 1")] : [])
            + (version >= 14 ? [("graph table", "(s.is_node = 1 OR s.is_edge = 1)")] : [])
    }

    /// The kind of a table in the row `k` of `sys.tables`, each asked only of
    /// a server that has it
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-tables-transact-sql).
    /// No table is of two kinds: the history of a memory-optimized table is on
    /// disk
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/tables/system-versioned-temporal-tables-with-memory-optimized-tables).
    private var tableKind: String {
        let kinds: [(since: Int64, condition: String, kind: TableRules.TableKind)] = [
            (13, "k.temporal_type = 1", .history), (16, "k.ledger_type = 1", .history), (13, "k.is_external = 1", .external),
            (12, "k.is_memory_optimized = 1", .memoryOptimized),
        ]
        let ordinary = "'\(TableRules.TableKind.ordinary.rawValue)'"
        let special = kinds.filter { version >= $0.since }.map { "WHEN \($0.condition) THEN '\($0.kind.rawValue)'" }
        return special.isEmpty ? ordinary : "CASE \(special.joined(separator: " ")) ELSE \(ordinary) END"
    }

    private func objects(_ texts: [String: String]) async throws -> [SQLServerCatalog.Object] {
        let isWritten = objects != nil ? "" : unwrittenTables.map {
            "AND NOT EXISTS (SELECT 1 FROM sys.tables s WHERE s.object_id = o.object_id AND \($0.condition))"
        }.joined(separator: "\n              ")
        // It came with SQL Server 2016; 2 is the table and 1 its history
        // (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-tables-transact-sql).
        let isVersioned = version >= 13
            ? "CASE WHEN EXISTS (SELECT 1 FROM sys.tables h WHERE h.object_id = o.object_id AND h.temporal_type = 2) THEN 1 ELSE 0 END" : "0"
        // The rows are in index 0 or 1, and its partitioning column has the
        // ordinal 1 there
        // (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-index-columns-transact-sql).
        // It is read with the table, while the scheme needs a right of its own.
        return try await queryAll(
            """
            SELECT o.object_id, SCHEMA_NAME(o.schema_id), o.name, RTRIM(o.type), CONVERT(int, o.parent_object_id),
                   m.uses_quoted_identifier, m.uses_ansi_nulls, t.is_disabled,
                   (SELECT TOP (1) p.data_compression_desc FROM sys.partitions p
                    WHERE p.object_id = o.object_id AND p.index_id = 0 AND p.data_compression > 0), \(isVersioned),
                   (SELECT TOP (1) 'ON ' + ISNULL(QUOTENAME(s.name), '[?]') + ' (' + QUOTENAME(COL_NAME(c.object_id, c.column_id)) + ')'
                    FROM sys.index_columns c JOIN sys.indexes i ON i.object_id = c.object_id AND i.index_id = c.index_id
                    LEFT JOIN sys.partition_schemes s ON s.data_space_id = i.data_space_id
                    WHERE c.object_id = o.object_id AND c.index_id IN (0, 1) AND c.partition_ordinal = 1),
                   (SELECT \(tableKind) FROM sys.tables k WHERE k.object_id = o.object_id)
            FROM sys.objects o
            LEFT JOIN sys.sql_modules m ON m.object_id = o.object_id
            LEFT JOIN sys.triggers t ON t.object_id = o.object_id
            WHERE o.is_ms_shipped = 0 AND o.type IN ('U', 'V', 'P', 'FN', 'IF', 'TF', 'TR') AND \(only("o.object_id"))
              \(isWritten)
            ORDER BY SCHEMA_NAME(o.schema_id), o.name
            """
        ).requiring(columns: 12).compactMap { row in
            guard let id = row.integer(0), let schema = row.text(1), let name = row.text(2), let type = row.text(3) else { return nil }
            return SQLServerCatalog.Object(
                id: id, schema: schema, name: name, type: type, parent: row.integer(4) ?? 0, definition: texts["m\(id)"],
                usesQuotedIdentifier: row[5] != .bool(false), usesANSINulls: row[6] != .bool(false), isDisabled: row.flag(7),
                dataCompression: row.text(8), isVersioned: row.integer(9) == 1, partitioning: row.text(10),
                kind: row.text(11).flatMap(TableRules.TableKind.init(rawValue:))
            )
        }
    }

    /// Of tables and of table types.
    private func columns(_ texts: [String: String]) async throws -> [SQLServerCatalog.Column] {
        // Both came with SQL Server 2016
        // (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-columns-transact-sql).
        let protection = version >= 13
            ? "CASE WHEN c.is_masked = 1 THEN 'MASKED' END, CASE WHEN c.encryption_type IS NOT NULL THEN 'ENCRYPTED' END"
            : "NULL, NULL"
        return try await queryAll(
            """
            SELECT c.object_id, c.column_id, c.name, t.is_user_defined, SCHEMA_NAME(t.schema_id), t.name, b.name,
                   CONVERT(int, c.max_length), CONVERT(int, c.precision), CONVERT(int, c.scale), c.is_nullable,
                   CASE WHEN t.is_user_defined = 0 AND c.collation_name <> CONVERT(nvarchar(128), DATABASEPROPERTYEX(DB_NAME(), 'Collation'))
                        THEN c.collation_name END,
                   CASE WHEN i.object_id IS NOT NULL
                        THEN CONVERT(varchar(40), CONVERT(decimal(38, 0), i.seed_value)) + ', '
                             + CONVERT(varchar(40), CONVERT(decimal(38, 0), i.increment_value)) END,
                   i.is_not_for_replication, c.is_sparse, c.is_rowguidcol, c.is_column_set, c.is_computed, k.is_persisted,
                   d.object_id, CASE WHEN d.is_system_named = 0 THEN d.name END, d.name,
                   CASE WHEN c.default_object_id <> 0 THEN 1 ELSE 0 END,
                   CASE WHEN c.rule_object_id <> 0 THEN 'sp_bindrule' END, CASE WHEN c.xml_collection_id <> 0 THEN 'XML SCHEMA COLLECTION' END,
                   CASE WHEN c.is_filestream = 1 THEN 'FILESTREAM' END, \(protection)
            FROM sys.columns c
            JOIN sys.types t ON t.user_type_id = c.user_type_id
            LEFT JOIN sys.types b ON b.user_type_id = CASE WHEN t.is_user_defined = 1 THEN t.system_type_id ELSE t.user_type_id END
            LEFT JOIN sys.identity_columns i ON i.object_id = c.object_id AND i.column_id = c.column_id
            LEFT JOIN sys.computed_columns k ON k.object_id = c.object_id AND k.column_id = c.column_id
            LEFT JOIN sys.default_constraints d ON d.object_id = c.default_object_id
            WHERE c.object_id IN (\(tables)) AND NOT EXISTS (SELECT 1 FROM sys.views v WHERE v.object_id = c.object_id)
            ORDER BY c.object_id, c.column_id
            """
        ).compactMap { row in
            guard let object = row.integer(0), let number = row.integer(1), let name = row.text(2), let schema = row.text(4),
                  let type = row.text(5) else { return nil }
            let base = row.text(6) ?? type
            return SQLServerCatalog.Column(
                object: object, number: number, name: name,
                type: row.flag(3)
                    ? SQLServerCatalog.qualified(schema, type)
                    : Self.typeText(type, length: row.integer(7) ?? 0, precision: row.integer(8) ?? 0, scale: row.integer(9) ?? 0),
                baseType: base, isNullable: row.flag(10), collation: row.text(11), identity: row.text(12),
                isNotForReplication: row.flag(13), isSparse: row.flag(14), isRowGUID: row.flag(15), isColumnSet: row.flag(16),
                computed: row.flag(17) ? texts["c\(object).\(number)"] ?? "NULL" : nil, isPersisted: row.flag(18),
                defaultName: row.text(20), defaultValue: row.integer(19).flatMap { texts["d\($0)"] },
                defaultConstraint: row.text(21), hasDefault: row.integer(22) == 1,
                otherAttributes: (23...27).compactMap { row.text($0) }
            )
        }
    }

    /// `max_length` counts bytes, two for a character of `nchar`, and is -1
    /// for `max`
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-columns-transact-sql).
    static func typeText(_ name: String, length: Int64, precision: Int64, scale: Int64) -> String {
        switch name {
        case "char", "varchar", "binary", "varbinary": "\(name)(\(length < 0 ? "max" : String(length)))"
        case "nchar", "nvarchar": "\(name)(\(length < 0 ? "max" : String(length / 2)))"
        case "decimal", "numeric": "\(name)(\(precision), \(scale))"
        case "datetime2", "datetimeoffset", "time": "\(name)(\(scale))"
        default: name
        }
    }

    private func indexes(_ texts: [String: String]) async throws -> [SQLServerCatalog.Index] {
        // In a query of its own: joined to the columns of the indexes, this
        // view made the reading of 500 tables take 3.2 s instead of 0.2
        // (SQL Server 2022).
        let systemNamed = Set(try await queryAll(
            """
            SELECT k.parent_object_id, CONVERT(int, k.unique_index_id) FROM sys.key_constraints k
            WHERE k.is_system_named = 1 AND \(only("k.parent_object_id"))
            """
        ).map { [$0.integer(0), $0.integer(1)] })
        let rows = try await queryAll(
            """
            SELECT i.object_id, CONVERT(int, i.index_id), i.name, CONVERT(int, i.type), i.is_unique,
                   CASE WHEN i.is_primary_key = 1 THEN 'PK' WHEN i.is_unique_constraint = 1 THEN 'UQ' END,
                   CONVERT(int, i.fill_factor), i.is_padded, i.ignore_dup_key, i.allow_row_locks, i.allow_page_locks, i.is_disabled,
                   (SELECT TOP (1) p.data_compression_desc FROM sys.partitions p
                    WHERE p.object_id = i.object_id AND p.index_id = i.index_id AND p.data_compression IN (1, 2, 4)),
                   COL_NAME(c.object_id, c.column_id), c.is_descending_key, c.is_included_column, i.has_filter
            FROM sys.indexes i
            JOIN sys.index_columns c ON c.object_id = i.object_id AND c.index_id = i.index_id
            WHERE i.object_id IN (\(tables)) AND i.type IN (1, 2, 5, 6, 7) AND i.is_hypothetical = 0
              AND (c.key_ordinal > 0 OR c.is_included_column = 1 OR i.type IN (5, 6))
            ORDER BY i.object_id, i.index_id, c.is_included_column, c.key_ordinal, c.index_column_id
            """
        ).requiring(columns: 17)
        var indexes: [SQLServerCatalog.Index] = []
        var last: [Int64?] = []
        for row in rows {
            guard let object = row.integer(0), let number = row.integer(1), let name = row.text(2), let type = row.integer(3),
                  let column = row.text(13) else { continue }
            if last != [object, number] {
                last = [object, number]
                var options: [String] = []
                if let factor = row.integer(6), factor > 0 { options.append("FILLFACTOR = \(factor)") }
                if row.flag(7) { options.append("PAD_INDEX = ON") }
                if row.flag(8) { options.append("IGNORE_DUP_KEY = ON") }
                if row[9] == .bool(false) { options.append("ALLOW_ROW_LOCKS = OFF") }
                if row[10] == .bool(false) { options.append("ALLOW_PAGE_LOCKS = OFF") }
                if let compression = row.text(12) { options.append("DATA_COMPRESSION = \(compression)") }
                indexes.append(.init(
                    object: object, name: name, type: type, isUnique: row.flag(4), constraintType: row.text(5),
                    isSystemNamed: systemNamed.contains(last), filter: texts["i\(object).\(number)"], hasFilter: row.flag(16), options: options, isDisabled: row.flag(11)
                ))
            }
            indexes[indexes.count - 1].columns.append(.init(name: column, isDescending: row.flag(14), isIncluded: row.flag(15)))
        }
        return indexes
    }

    private func foreignKeys() async throws -> [SQLServerCatalog.ForeignKey] {
        let rows = try await queryAll(
            """
            SELECT f.object_id, f.parent_object_id, f.name, f.is_system_named, COL_NAME(c.parent_object_id, c.parent_column_id),
                   f.referenced_object_id, OBJECT_SCHEMA_NAME(f.referenced_object_id), OBJECT_NAME(f.referenced_object_id),
                   COL_NAME(c.referenced_object_id, c.referenced_column_id),
                   REPLACE(f.delete_referential_action_desc, '_', ' '), REPLACE(f.update_referential_action_desc, '_', ' '),
                   f.is_disabled, f.is_not_trusted, f.is_not_for_replication
            FROM sys.foreign_keys f
            JOIN sys.foreign_key_columns c ON c.constraint_object_id = f.object_id
            WHERE f.is_ms_shipped = 0 AND \(only("f.parent_object_id"))
            ORDER BY f.parent_object_id, f.name, f.object_id, c.constraint_column_id
            """
        )
        var keys: [SQLServerCatalog.ForeignKey] = []
        var last: Int64?
        for row in rows {
            guard let id = row.integer(0), let object = row.integer(1), let name = row.text(2), let column = row.text(4),
                  let referenced = row.integer(5), let schema = row.text(6), let table = row.text(7), let other = row.text(8)
            else { continue }
            if last != id {
                last = id
                keys.append(.init(
                    object: object, name: name, isSystemNamed: row.flag(3), columns: [], referenced: referenced,
                    referencedTable: SQLServerCatalog.qualified(schema, table), referencedColumns: [],
                    onDelete: row.text(9) ?? "NO ACTION", onUpdate: row.text(10) ?? "NO ACTION",
                    isDisabled: row.flag(11), isNotTrusted: row.flag(12), isNotForReplication: row.flag(13)
                ))
            }
            keys[keys.count - 1].columns.append(column)
            keys[keys.count - 1].referencedColumns.append(other)
        }
        return keys
    }

    private func checks(_ texts: [String: String]) async throws -> [SQLServerCatalog.Check] {
        try await queryAll(
            """
            SELECT k.object_id, k.parent_object_id, k.name, k.is_system_named, k.is_disabled, k.is_not_trusted, k.is_not_for_replication
            FROM sys.check_constraints k WHERE \(only("k.parent_object_id")) ORDER BY k.parent_object_id, k.name
            """
        ).compactMap { row in
            guard let id = row.integer(0), let object = row.integer(1), let name = row.text(2) else { return nil }
            let definition = texts["k\(id)"]
            return SQLServerCatalog.Check(
                object: object, name: name, isSystemNamed: row.flag(3), definition: definition ?? "", isDisabled: row.flag(4),
                isNotTrusted: row.flag(5), isNotForReplication: row.flag(6), isReadable: definition != nil
            )
        }
    }

    private func types() async throws -> [SQLServerCatalog.UserType] {
        try await queryAll(
            """
            SELECT t.user_type_id, SCHEMA_NAME(t.schema_id), t.name, b.name, CONVERT(int, t.max_length), CONVERT(int, t.precision),
                   CONVERT(int, t.scale), t.is_nullable, y.type_table_object_id
            FROM sys.types t
            LEFT JOIN sys.types b ON b.user_type_id = t.system_type_id
            LEFT JOIN sys.table_types y ON y.user_type_id = t.user_type_id
            WHERE t.is_user_defined = 1 AND t.is_assembly_type = 0
            ORDER BY SCHEMA_NAME(t.schema_id), t.name
            """
        ).compactMap { row in
            guard let id = row.integer(0), let schema = row.text(1), let name = row.text(2) else { return nil }
            let base = row.text(3).map {
                Self.typeText($0, length: row.integer(4) ?? 0, precision: row.integer(5) ?? 0, scale: row.integer(6) ?? 0)
            }
            return SQLServerCatalog.UserType(
                id: id, schema: schema, name: name, base: base, isNullable: row.flag(7), table: row.integer(8)
            )
        }
    }

    private func sequences() async throws -> [SQLServerCatalog.Sequence] {
        func number(_ column: String) -> String { "CONVERT(varchar(40), CONVERT(decimal(38, 0), q.\(column)))" }
        return try await queryAll(
            """
            SELECT q.object_id, SCHEMA_NAME(q.schema_id), q.name, t.is_user_defined, SCHEMA_NAME(t.schema_id), t.name,
                   CONVERT(int, q.precision), \(number("start_value")), \(number("increment")), \(number("minimum_value")),
                   \(number("maximum_value")), q.is_cycling, q.is_cached, q.cache_size
            FROM sys.sequences q JOIN sys.types t ON t.user_type_id = q.user_type_id
            WHERE q.is_ms_shipped = 0 ORDER BY SCHEMA_NAME(q.schema_id), q.name
            """
        ).compactMap { row in
            guard let id = row.integer(0), let schema = row.text(1), let name = row.text(2), let typeSchema = row.text(4),
                  let type = row.text(5), let start = row.text(7), let increment = row.text(8), let minimum = row.text(9),
                  let maximum = row.text(10) else { return nil }
            return SQLServerCatalog.Sequence(
                id: id, schema: schema, name: name,
                type: row.flag(3)
                    ? SQLServerCatalog.qualified(typeSchema, type)
                    : Self.typeText(type, length: 0, precision: row.integer(6) ?? 0, scale: 0),
                start: start, increment: increment, minimum: minimum, maximum: maximum, isCycling: row.flag(11),
                isCached: row.flag(12), cacheSize: row.integer(13)
            )
        }
    }

    /// The levels are those of `sp_addextendedproperty`
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-addextendedproperty-transact-sql).
    private func properties(_ texts: [String: String]) async throws -> [SQLServerCatalog.Property] {
        let level1 = """
            CASE RTRIM(COALESCE(q.type, o.type)) WHEN 'U' THEN 'TABLE' WHEN 'V' THEN 'VIEW' WHEN 'P' THEN 'PROCEDURE' WHEN 'SO' THEN 'SEQUENCE'
                 WHEN 'SN' THEN 'SYNONYM' ELSE 'FUNCTION' END
            """
        // sys.triggers and the constraint views have a parent; every other
        // object stands on its own.
        let ofObject = "AND \(only("COALESCE(q.object_id, o.object_id)"))"
        return try await queryAll(
            """
            SELECT p.name, CONVERT(nvarchar(4000), p.value), COALESCE(q.object_id, o.object_id), NULL,
                   SCHEMA_NAME(COALESCE(q.schema_id, o.schema_id)), \(level1), COALESCE(q.name, o.name),
                   CASE WHEN p.class = 7 THEN 'INDEX' WHEN p.class = 2 THEN 'PARAMETER' WHEN p.minor_id > 0 THEN 'COLUMN'
                        WHEN o.type = 'TR' THEN 'TRIGGER' WHEN q.object_id IS NOT NULL THEN 'CONSTRAINT' END,
                   CASE WHEN p.class = 7 THEN (SELECT i.name FROM sys.indexes i WHERE i.object_id = p.major_id AND i.index_id = p.minor_id)
                        WHEN p.class = 2 THEN (SELECT a.name FROM sys.parameters a WHERE a.object_id = p.major_id AND a.parameter_id = p.minor_id)
                        WHEN p.minor_id > 0 THEN COL_NAME(p.major_id, p.minor_id) WHEN q.object_id IS NOT NULL THEN o.name END
            FROM sys.extended_properties p
            JOIN sys.objects o ON o.object_id = p.major_id AND o.is_ms_shipped = 0 AND o.type <> 'TT'
            LEFT JOIN sys.objects q ON q.object_id = o.parent_object_id AND q.type <> 'TT'
            WHERE p.class IN (1, 2, 7) \(ofObject)
            UNION ALL
            SELECT p.name, CONVERT(nvarchar(4000), p.value), NULL, NULL, SCHEMA_NAME(p.major_id), NULL, NULL, NULL, NULL
            FROM sys.extended_properties p WHERE p.class = 3 AND \(objects == nil ? "1 = 1" : "1 = 0")
            UNION ALL
            SELECT p.name, CONVERT(nvarchar(4000), p.value), NULL, p.major_id, SCHEMA_NAME(t.schema_id), 'TYPE', t.name, NULL, NULL
            FROM sys.extended_properties p JOIN sys.types t ON t.user_type_id = p.major_id
            WHERE p.class = 6 AND \(objects == nil ? "1 = 1" : "1 = 0")
            UNION ALL
            SELECT p.name, CONVERT(nvarchar(4000), p.value), NULL, NULL, NULL, NULL, NULL, NULL, NULL
            FROM sys.extended_properties p WHERE p.class = 0 AND \(objects == nil ? "1 = 1" : "1 = 0")
            """
        ).compactMap { row in
            guard let name = row.text(0) else { return nil }
            var levels: [String] = []
            if let schema = row.text(4) { levels += ["SCHEMA", schema] }
            for index in [5, 7] {
                if let kind = row.text(index), let name = row.text(index + 1) { levels += [kind, name] }
            }
            return SQLServerCatalog.Property(
                name: name, value: row.text(1) ?? "", object: row.integer(2), type: row.integer(3), levels: levels
            )
        }
    }

    /// `sys.sql_expression_dependencies` may be read by a member of
    /// `db_owner`, or after a grant
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-sql-expression-dependencies-transact-sql#permissions).
    /// Without it, objects of one kind stay in the order of their names, and
    /// a view that comes too early is reported by the restore.
    private func dependencies() async throws -> [SQLServerCatalog.Dependency] {
        let typed = """
            SELECT DISTINCT 'o' + CONVERT(varchar(12), c.object_id), 't' + CONVERT(varchar(12), t.user_type_id), 1
            FROM sys.columns c JOIN sys.types t ON t.user_type_id = c.user_type_id AND t.is_user_defined = 1
            UNION
            SELECT 'o' + CONVERT(varchar(12), a.object_id), 't' + CONVERT(varchar(12), t.user_type_id), 1
            FROM sys.parameters a JOIN sys.types t ON t.user_type_id = a.user_type_id AND t.is_user_defined = 1
            UNION
            SELECT 'o' + CONVERT(varchar(12), f.parent_object_id), 'o' + CONVERT(varchar(12), f.referenced_object_id), 0
            FROM sys.foreign_keys f
            """
        let expressions = """
            UNION
            SELECT 'o' + CONVERT(varchar(12), CASE WHEN o.type IN ('D', 'C') THEN o.parent_object_id ELSE o.object_id END),
                   CASE e.referenced_class WHEN 6 THEN 't' ELSE 'o' END + CONVERT(varchar(12), e.referenced_id),
                   CASE WHEN o.type = 'C' THEN 0 ELSE 1 END
            FROM sys.sql_expression_dependencies e JOIN sys.objects o ON o.object_id = e.referencing_id
            WHERE e.referencing_class = 1 AND e.referenced_class IN (1, 6) AND e.referenced_id IS NOT NULL
              AND e.referenced_database_name IS NULL AND e.referenced_server_name IS NULL
            """
        let rows: [[BerryValue]]
        do {
            rows = try await queryAll("\(typed)\n\(expressions)")
        } catch DriverError.queryFailed(_, let code, _) where ![701, 8645].contains(code) {
            // Not when the server had no memory for it, which says nothing
            // about the rights of the login.
            rows = try await queryAll(typed)
        }
        return rows.compactMap { row in
            guard let object = row.text(0), let needed = row.text(1), object != needed else { return nil }
            return SQLServerCatalog.Dependency(object: object, needed: needed, isForCreation: row.integer(2) == 1)
        }
    }

    /// The names of some catalog views have a collation of their own, which
    /// UNION refuses to mix with the database's.
    private static func union(_ queries: [String], columns: [String]) -> String {
        let list = columns.map { ["kind", "name"].contains($0) ? "CONVERT(nvarchar(600), \($0)) COLLATE DATABASE_DEFAULT AS \($0)" : $0 }
        return queries.map { query in
            "SELECT \(list.joined(separator: ", ")) FROM (\(query)) q (\(columns.joined(separator: ", ")))"
        }.joined(separator: "\nUNION ALL\n")
    }

    /// What is written without one of its properties.
    private func missingParts() async throws -> [(object: Int64, leftOut: SchemaDump.LeftOut)] {
        let of = "SCHEMA_NAME(t.schema_id) + '.' + t.name"
        var queries = [
            """
            SELECT t.object_id, 'index', \(of) + '.' + i.name FROM sys.indexes i JOIN sys.objects t ON t.object_id = i.object_id
            WHERE i.type NOT IN (0, 1, 2, 5, 6, 7) AND t.is_ms_shipped = 0
            """,
            """
            SELECT t.object_id, 'statistics', \(of) + '.' + s.name FROM sys.stats s JOIN sys.objects t ON t.object_id = s.object_id
            WHERE s.user_created = 1 AND t.is_ms_shipped = 0
            """,
            """
            SELECT t.object_id, 'full-text index', \(of) FROM sys.fulltext_indexes i JOIN sys.objects t ON t.object_id = i.object_id
            """,
            """
            SELECT DISTINCT t.object_id, 'partitioning', \(of) + '.' + ISNULL(i.name, 'heap')
            FROM sys.indexes i JOIN sys.objects t ON t.object_id = i.object_id JOIN sys.partition_schemes p ON p.data_space_id = i.data_space_id
            """,
            """
            SELECT t.object_id, 'bound default or rule', \(of) + '.' + c.name FROM sys.columns c JOIN sys.tables t ON t.object_id = c.object_id
            WHERE c.rule_object_id <> 0
               OR c.default_object_id <> 0 AND NOT EXISTS (SELECT 1 FROM sys.default_constraints d WHERE d.object_id = c.default_object_id)
            """,
            """
            SELECT t.object_id, 'XML schema of the column', \(of) + '.' + c.name FROM sys.columns c JOIN sys.tables t ON t.object_id = c.object_id
            WHERE c.xml_collection_id <> 0
            """,
            """
            SELECT t.object_id, 'type of the values in the column', \(of) + '.' + c.name
            FROM sys.columns c JOIN sys.tables t ON t.object_id = c.object_id WHERE TYPE_NAME(c.system_type_id) = 'sql_variant'
            """,
            "SELECT t.object_id, 'file stream', \(of) + '.' + c.name FROM sys.columns c JOIN sys.tables t ON t.object_id = c.object_id WHERE c.is_filestream = 1",
        ]
        if version >= 13 {
            queries += [
                "SELECT t.object_id, 'system versioning', \(of) FROM sys.tables t WHERE t.temporal_type = 2",
                "SELECT t.object_id, 'memory optimization', \(of) FROM sys.tables t WHERE t.is_memory_optimized = 1",
                "SELECT t.object_id, 'data mask', \(of) + '.' + c.name FROM sys.masked_columns c JOIN sys.tables t ON t.object_id = c.object_id WHERE c.is_masked = 1",
                "SELECT t.object_id, 'column encryption', \(of) + '.' + c.name FROM sys.columns c JOIN sys.tables t ON t.object_id = c.object_id WHERE c.encryption_type IS NOT NULL",
            ]
        }
        return try await queryAll(Self.union(queries, columns: ["id", "kind", "name"]) + "\nORDER BY 2, 3").compactMap { row in
            guard let object = row.integer(0), let kind = row.text(1), let name = row.text(2) else { return nil }
            return (object, .init(kind: kind, name: name, reason: .notSupported))
        }
    }

    /// Of a credential, a key or an external source nothing but the name is
    /// read: its definition can hold a secret.
    private func others() async throws -> [SchemaDump.LeftOut] {
        var queries = [
            "SELECT 'XML schema collection', SCHEMA_NAME(schema_id) + '.' + name, 0 FROM sys.xml_schema_collections WHERE xml_collection_id > 65535",
            "SELECT 'assembly', name, 0 FROM sys.assemblies WHERE is_user_defined = 1",
            """
            SELECT CASE type WHEN 'SQ' THEN 'service queue' WHEN 'D' THEN 'default' WHEN 'R' THEN 'rule' ELSE 'CLR object' END,
                   SCHEMA_NAME(schema_id) + '.' + name, 0
            FROM sys.objects WHERE is_ms_shipped = 0
              AND (type IN ('SQ', 'R', 'PC', 'FS', 'FT', 'AF', 'TA', 'X') OR type = 'D' AND parent_object_id = 0)
            """,
            "SELECT 'CLR type', SCHEMA_NAME(schema_id) + '.' + name, 0 FROM sys.types WHERE is_user_defined = 1 AND is_assembly_type = 1",
            "SELECT 'database trigger', name, 0 FROM sys.triggers WHERE parent_class = 0 AND is_ms_shipped = 0",
            "SELECT 'partition function', name, 0 FROM sys.partition_functions",
            "SELECT 'partition scheme', name, 0 FROM sys.partition_schemes",
            "SELECT 'full-text catalog', name, 0 FROM sys.fulltext_catalogs",
            "SELECT 'service', name, 0 FROM sys.services WHERE service_id > 65535",
            "SELECT 'symmetric key', name, 1 FROM sys.symmetric_keys",
            "SELECT 'asymmetric key', name, 1 FROM sys.asymmetric_keys",
            "SELECT 'certificate', name, 1 FROM sys.certificates",
        ] + unwrittenTables.map {
            "SELECT '\($0.kind)', SCHEMA_NAME(s.schema_id) + '.' + s.name, 0 FROM sys.tables s WHERE \($0.condition)"
        }
        if version >= 13 {
            queries += [
                "SELECT 'security policy', SCHEMA_NAME(schema_id) + '.' + name, 0 FROM sys.security_policies",
                "SELECT 'credential', name, 1 FROM sys.database_scoped_credentials",
                "SELECT 'external data source', name, 1 FROM sys.external_data_sources",
            ]
        }
        return try await queryAll(Self.union(queries, columns: ["kind", "name", "secret"]) + "\nORDER BY 1, 2").compactMap { row in
            guard let kind = row.text(0), let name = row.text(1) else { return nil }
            return SchemaDump.LeftOut(kind: kind, name: name, reason: row.integer(2) == 1 ? .mayHoldSecret : .notSupported)
        }
    }
}
