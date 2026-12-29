/// Schema description types — introspection results,
/// fed into SchemaCatalog to serve the sidebar and autocomplete.

public struct DatabaseInfo: Sendable, Hashable {
    public let name: String
    /// The server's own, as `mysql` or `tempdb`, or a template for new ones.
    public let isSystem: Bool

    public init(name: String, isSystem: Bool = false) {
        self.name = name
        self.isSystem = isSystem
    }
}

public enum SchemaObjectKind: String, Sendable, Hashable {
    case table
    case view
    case function
    case procedure
    case trigger
    case index

 /// Whether the object holds rows and can open in a data grid.
 /// Routines and triggers are DDL-only in the sidebar.
    public var isRelational: Bool { self == .table || self == .view }
}

public struct SchemaObject: Sendable, Hashable, Identifiable {
    public let kind: SchemaObjectKind
    public let name: String
    /// Database/schema containing the object — nil for SQLite (one file = one db).
    public let database: String?
    /// The database the object was listed in, on a server where `database` is
    /// a schema of the connection's current database and a statement can
    /// change which one that is. Nil elsewhere. A saved artifact refers to
    /// the object by `id`, so the value is not part of it.
    public let catalog: String?

    public var ref: TableRef { TableRef(database: database, name: name, catalog: catalog) }

    public var id: String { "\(database ?? "").\(kind.rawValue).\(name)" }

    /// Display form for "Copy Qualified Name" (sidebar) — `database.name` when
    /// the driver has a database/schema concept, else the bare name (SQLite).
    public var qualifiedName: String {
        database.map { "\($0).\(name)" } ?? name
    }

    public init(kind: SchemaObjectKind, name: String, database: String? = nil, catalog: String? = nil) {
        self.kind = kind
        self.name = name
        self.database = database
        self.catalog = catalog
    }
}

public struct TableRef: Codable, Sendable, Hashable {
    public let database: String?
    public let name: String
    /// Same meaning as `SchemaObject.catalog`. No statement text holds it:
    /// whoever runs one on the table binds the session to it.
    public let catalog: String?
    public init(database: String? = nil, name: String, catalog: String? = nil) {
        self.database = database
        self.name = name
        self.catalog = catalog
    }
}

package extension TableRef {
    static let separator = "\u{1F}"

    /// Without `catalog`.
    var spelledOut: String { (database ?? "").spelledOut + Self.separator + name.spelledOut }
}

package extension String {
    /// The name in ASCII, distinct for every distinct sequence of Unicode
    /// scalars. `String` compares two normalization forms of a word as equal,
    /// and PostgreSQL and SQLite keep them as two names. The backslash is
    /// written as a code too, or the name `\u{e9}` would read as `é`.
    var spelledOut: String {
        // Most names have nothing to write as a code.
        if utf8.allSatisfy({ (0x20..<0x80).contains($0) && $0 != UInt8(ascii: "\\") }) { return self }
        var result = ""
        for scalar in unicodeScalars {
            if scalar.isASCII, scalar.value >= 0x20, scalar != "\\" {
                result.unicodeScalars.append(scalar)
            } else {
                result += "\\u{" + String(scalar.value, radix: 16) + "}"
            }
        }
        return result
    }
}

public struct ColumnInfo: Sendable, Hashable {
    public let name: String
    public let declaredType: String
    public let isNullable: Bool
    public let defaultValue: String?
    public let isPrimaryKey: Bool
    /// The type with its length, precision and scale from an engine whose
    /// `declaredType` leaves them out, as SQL Server's does; nil elsewhere.
    public let exactType: String?
    /// The default as SQL from a server whose `defaultValue` gives a text
    /// without its quotes and an expression without its parentheses, so that
    /// `'uuid()'` and `(uuid())` look the same, as MySQL does; nil elsewhere.
    public let exactDefault: String?

    public init(name: String, declaredType: String, isNullable: Bool,
                defaultValue: String?, isPrimaryKey: Bool, exactType: String? = nil, exactDefault: String? = nil) {
        self.name = name
        self.declaredType = declaredType
        self.isNullable = isNullable
        self.defaultValue = defaultValue
        self.isPrimaryKey = isPrimaryKey
        self.exactType = exactType
        self.exactDefault = exactDefault
    }
}

public struct IndexInfo: Sendable, Hashable {
    public let name: String
    public let isUnique: Bool
    public let columns: [String]
    public init(name: String, isUnique: Bool, columns: [String]) {
        self.name = name
        self.isUnique = isUnique
        self.columns = columns
    }
}

/// What happens to the rows that reference a row when it is deleted or its
/// key changes. The raw value is the SQL after `ON DELETE` or `ON UPDATE`.
public enum ForeignKeyAction: String, Sendable, Hashable, CaseIterable {
    case noAction = "NO ACTION"
    case cascade = "CASCADE"
    case setNull = "SET NULL"
    case restrict = "RESTRICT"
    case setDefault = "SET DEFAULT"
}

public struct ForeignKeyInfo: Sendable, Hashable {
    public let column: String
    public let referencedSchema: String?
    public let referencedTable: String
    public let referencedColumn: String
    /// Nil when the catalog's answer is missing or not one of the known
    /// actions. It is not `noAction`: a reader that writes the key again
    /// must not drop a rule it was never told about.
    public let onDelete: ForeignKeyAction?
    public let onUpdate: ForeignKeyAction?

    public init(
        column: String,
        referencedSchema: String? = nil,
        referencedTable: String,
        referencedColumn: String,
        onDelete: ForeignKeyAction? = nil,
        onUpdate: ForeignKeyAction? = nil
    ) {
        self.column = column
        self.referencedSchema = referencedSchema
        self.referencedTable = referencedTable
        self.referencedColumn = referencedColumn
        self.onDelete = onDelete
        self.onUpdate = onUpdate
    }
}

public struct TableDetail: Sendable {
    public let ref: TableRef
    public let columns: [ColumnInfo]
    public let indexes: [IndexInfo]
    public let foreignKeys: [ForeignKeyInfo]
    /// Nil when the driver did not read them, which is not the same as a
    /// table without any. `indexes` cannot stand in: `IndexInfo.isUnique` is
    /// also true for an index over only some of the rows.
    public let uniqueKeys: [UniqueKey]?

    public init(ref: TableRef, columns: [ColumnInfo],
                indexes: [IndexInfo], foreignKeys: [ForeignKeyInfo], uniqueKeys: [UniqueKey]? = nil) {
        self.ref = ref
        self.columns = columns
        self.indexes = indexes
        self.foreignKeys = foreignKeys
        self.uniqueKeys = uniqueKeys
    }
}

/// Which schemas a harvest reads. `allUserSchemas` is the default scope:
/// every schema except the engine's own system schemas, which each driver
/// names. On MySQL and MariaDB, where a schema is a database, it is the
/// connection's database when one is selected, and every database but the
/// system ones only when none is. Engines with a single namespace ignore the
/// scope.
public enum SchemaScope: Sendable, Hashable {
    case allUserSchemas
    case schemas([String])
}

/// An introspector of an engine that has schemas in a database and lists them
/// without their objects. On SQL Server `objects(in:)` reads one schema, so
/// the others have to be known by name first.
public protocol SchemaNamesReading: Introspector {
    /// By name: the schemas that people made and the default one, also when
    /// they are empty. One that the server made is there when it holds a table
    /// or a view, but never those of its catalog.
    func schemaNames() async throws -> [String]
}

/// One table or view as the catalog lists it, with the engine's own
/// fingerprint of its definition, computed in the same query that lists the
/// object. Two equal fingerprints mean the definition did not change; the
/// value is otherwise opaque. Nil when the engine has no such signal, in
/// which case the table is fetched in full on every change of the catalog
/// version.
public struct SchemaObjectSummary: Sendable, Hashable {
    public let ref: TableRef
    public let kind: SchemaObjectKind
    public let fingerprint: String?

    public init(ref: TableRef, kind: SchemaObjectKind, fingerprint: String?) {
        self.ref = ref
        self.kind = kind
        self.fingerprint = fingerprint
    }
}

/// One column pair of a foreign key, listed for a whole scope at once. A
/// multi-column key is one element per pair, as `ForeignKeyInfo` models it
/// per table.
public struct ForeignKeyRelation: Sendable, Hashable {
    public let source: TableRef
    public let column: String
    public let target: TableRef
    public let referencedColumn: String
    public let constraintName: String?
    /// The pair's place in its key, from an engine that lists keys without a
    /// name. A pair that does not come after the one listed before it starts
    /// another key.
    public let position: Int?

    public init(
        source: TableRef, column: String, target: TableRef, referencedColumn: String,
        constraintName: String? = nil, position: Int? = nil
    ) {
        self.source = source
        self.column = column
        self.target = target
        self.referencedColumn = referencedColumn
        self.constraintName = constraintName
        self.position = position
    }
}

/// The tables and views that one view reads, as the catalog records them.
public struct ViewSources: Sendable, Hashable {
    public let view: TableRef
    public let sources: [TableRef]

    public init(view: TableRef, sources: [TableRef]) {
        self.view = view
        self.sources = sources
    }

    /// Puts the rows of a query together that lists one source per row, and
    /// a view that reads no table, such as `SELECT 1`, in a row without one.
    package static func grouped(_ rows: [(view: TableRef, source: TableRef?)]) -> [ViewSources] {
        var order: [TableRef] = []
        var sources: [TableRef: [TableRef]] = [:]
        for row in rows {
            if sources[row.view] == nil { order.append(row.view) }
            sources[row.view, default: []] += row.source.map { [$0] } ?? []
        }
        return order.map { ViewSources(view: $0, sources: sources[$0] ?? []) }
    }
}

/// Best-effort quick-info stats for a table. `estimatedRowCount` is a
/// cheap catalog estimate where the DBMS tracks one (Postgres/MySQL/DynamoDB),
/// an exact `COUNT(*)` for SQLite (no catalog estimate available there). Any
/// field the DBMS doesn't support/expose is nil — the UI shows "—" for it,
/// never a fake value.
public struct TableStats: Sendable {
    public let estimatedRowCount: Int64?
    public let sizeBytes: Int64?
    public let engine: String?
    /// Whether `engine` undoes the table's rows with a transaction. Nil where
    /// it is not known, as for a view, or where every table does.
    public let engineSupportsTransactions: Bool?
    public let comment: String?
    /// How many partitions hold the rows of a partitioned table, whose rows
    /// and size are then those of the partitions together. Nil for a table
    /// that holds its own, and where the driver does not tell them apart.
    public let partitionCount: Int64?
    /// How `estimatedRowCount` is known, without the time it was read, which
    /// the reader knows.
    public let rowEvidence: Evidence

    public init(
        estimatedRowCount: Int64?, sizeBytes: Int64?, engine: String?, engineSupportsTransactions: Bool? = nil,
        comment: String?, partitionCount: Int64? = nil, rowEvidence: Evidence = Evidence(count: .estimate)
    ) {
        self.estimatedRowCount = estimatedRowCount
        self.sizeBytes = sizeBytes
        self.engine = engine
        self.engineSupportsTransactions = engineSupportsTransactions
        self.comment = comment
        self.partitionCount = partitionCount
        self.rowEvidence = rowEvidence
    }
}

/// Hears how many rows the count of a table has passed when it ends, also
/// when it is stopped. A count that is stopped ends in an error, which has no
/// place for the number. What is read after the count can be stopped as well,
/// and the count is then complete.
public enum RowCounting {
    @TaskLocal public static var report: (@Sendable (_ rows: Int64, _ isComplete: Bool) -> Void)?
}
