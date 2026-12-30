import BerryDriverKit
import Foundation

/// What the catalog tells about a table before its rows are read.
struct ReadableTable: Sendable {
    let columns: [ColumnInfo]
    /// Nil when the table cannot be read in parts.
    let key: ReadingKey?
    /// False for a view and a foreign table. They can only be read in one go.
    let isStored: Bool
    /// Nil when it is not known, and `evidence` says why.
    let rows: Int64?
    let bytes: Int64?
    let evidence: Evidence
    /// By column that is read, an index that begins with it. Nil when the
    /// server did not tell the indexes.
    let leadingIndexes: [String: String]?
    /// Whether the last rows by `key` have one that no part can begin at
    /// (`ReadingStatements.typeOfLargestKey()`).
    var endsWithBlob = false
    /// Read together with the pages of `key`.
    var places = RowPlaces.byKey
    /// Whether the connection takes values as parameters. A part that has a
    /// beginning or an end needs them, and so does a sample that is spread
    /// over the key. As a literal, a date with a month or day of 0 could
    /// compare in another way and leave rows out.
    var takesParameters = true

    /// The key of a reading in parts that has not begun. One that has goes on
    /// by its key all the same, since such a row can have come meanwhile. Nil
    /// also where nobody could tell that the rows were numbered anew.
    var keyToStart: ReadingKey? { endsWithBlob || places == .numbers(schemaVersion: nil) || !takesParameters ? nil : key }
}

extension ReadableTable {
    /// Reads the catalog, and of a SQLite table the first and the last entry.
    static func read(for reading: TableReading, of session: Session, on connection: ReadingConnection) async throws -> ReadableTable {
        let driver = session.config.driver
        guard [.sqlite, .libsql, .postgres, .mysql, .sqlserver].contains(driver) else {
            throw DriverError.unsupported("The tables of this server cannot be read by statements.")
        }
        let version = session.serverVersion.known, dialect = session.dialect
        return try await connection.catalog { connection in
            let introspector = connection.introspector
            guard let detail = try await introspector.tableDetails([reading.table]).first else {
                throw DriverError.queryFailed(message: "Table \(reading.table.name) was not found", code: nil)
            }
            let rules = try await Self.rules(of: reading.table, on: connection)
            let storage = switch driver {
            case .postgres:
                try await Storage(
                    postgres: reading.table, detail: detail, version: version, dialect: dialect, on: connection
                )
            case .sqlite, .libsql:
                try await Storage(
                    sqlite: reading.table, detail: detail, rules: rules, driver: driver, dialect: dialect, on: connection
                )
            default:
                try await Storage(reading.table, detail: detail, rules: rules, driver: driver, on: connection)
            }
            var takesParameters = true
            if let deciding = connection as? any ValueFormDeciding {
                takesParameters = await deciding.valueForm(literals: "") == .parameters
            }
            return ReadableTable(
                columns: detail.columns, key: storage.key, isStored: storage.isStored, rows: storage.size.rows,
                bytes: storage.size.bytes, evidence: storage.size.evidence,
                leadingIndexes: rules.map { Self.leadingIndexes(for: Set(reading.measures.flatMap(\.columns)), in: $0) },
                endsWithBlob: storage.endsWithBlob, places: storage.places, takesParameters: takesParameters
            )
        }
    }

    /// Nil when the server refuses them, which does not keep the table from
    /// being read. In a scope of its own, since PostgreSQL empties the search
    /// path for it, and the table is named after it as the statements that
    /// read it name it.
    private static func rules(of table: TableRef, on connection: any DriverConnection) async throws -> TableRules? {
        do {
            return try await withCatalogReads(on: connection) {
                try await SchemaCatalog.rules(of: table, by: connection.introspector)
            }
        } catch DriverError.queryFailed {
            return nil
        }
    }

    /// Of the indexes that hold every row in order.
    private static func leadingIndexes(for columns: Set<String>, in rules: TableRules) -> [String: String] {
        var names: [String: String] = [:]
        for index in rules.indexes where index.filter == nil && index.isValid != false {
            let isOrdered = index.method.map { ["btree", "clustered", "nonclustered"].contains($0.lowercased()) } ?? true
            guard isOrdered, let first = index.parts.first, first.isExpression != true, columns.contains(first.text),
                  names[first.text] == nil
            else { continue }
            names[first.text] = index.name
        }
        return names
    }
}

/// How many rows a table has, as far as the server knows without counting.
private struct TableSize {
    let rows: Int64?
    let bytes: Int64?
    let evidence: Evidence

    init(rows: Int64?, bytes: Int64? = nil, evidence: Evidence) {
        var evidence = evidence
        evidence.readAt = Date()
        self.rows = rows
        self.bytes = bytes
        self.evidence = evidence
    }

    init(unknown reason: Evidence.Reason, bytes: Int64? = nil) {
        self.init(rows: nil, bytes: bytes, evidence: Evidence(count: .notCounted, reason: reason))
    }

    /// By the server's statistics. A server that refuses them leaves the
    /// size unknown, which does not keep the table from being read.
    ///
    /// No rows is only an answer where nothing is stored. MySQL gives a number
    /// that can be a day old
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-optimization.html),
    /// so a table that was filled since would pass for an empty one.
    static func statistics(
        of table: TableRef, ifNone reason: Evidence.Reason, on connection: any DriverConnection
    ) async throws -> TableSize {
        do {
            let stats = try await withCatalogReads(on: connection) { try await connection.introspector.tableStats(table) }
            guard let rows = stats.estimatedRowCount, rows > 0 || stats.rowEvidence.count == .exact else {
                return TableSize(unknown: stats.rowEvidence.reason ?? reason, bytes: stats.sizeBytes)
            }
            return TableSize(rows: rows, bytes: stats.sizeBytes, evidence: stats.rowEvidence)
        } catch DriverError.queryFailed(let message, _, _) {
            return TableSize(unknown: .failed(message))
        }
    }
}

/// Where the rows of a table are found again, as far as a statement tells.
/// Parts of the table from before and after they moved do not add up to it.
enum RowPlaces: Sendable, Equatable {
    /// By a key that is in the row, and moves with it.
    case byKey
    /// On pages of PostgreSQL, with the file of each table that has some of
    /// the rows, also of one that is empty. A partition comes and goes, and
    /// VACUUM FULL, CLUSTER and TRUNCATE give a table another file
    /// (https://www.postgresql.org/docs/current/storage-file-layout.html).
    case files([TableRef: Int64?])
    /// By the number that SQLite gives to a row. VACUUM can give it another
    /// one (https://www.sqlite.org/lang_vacuum.html), and changes the version
    /// of the schema, as every change of a table does
    /// (https://github.com/sqlite/sqlite/blob/master/src/vacuum.c). Nil where
    /// the server does not tell the version.
    case numbers(schemaVersion: String?)

    /// The same for the present table. Sends nothing for a key.
    func now(of table: TableRef, in session: Session, on connection: ReadingConnection) async throws -> RowPlaces {
        let dialect = session.dialect
        return switch self {
        case .byKey: self
        case .files: try await connection.catalog { try await Storage.relations(of: table, dialect: dialect, on: $0).places }
        case .numbers: try await connection.catalog { try await .numbers(schemaVersion: Storage.schemaVersion(on: $0)) }
        }
    }
}

/// How a table is kept, which decides in which ways it can be read.
private struct Storage {
    let isStored: Bool
    let key: ReadingKey?
    let size: TableSize
    var endsWithBlob = false
    var places = RowPlaces.byKey

    /// Of MySQL, MariaDB and SQL Server.
    init(
        _ table: TableRef, detail: TableDetail, rules: TableRules?, driver: DriverID, on connection: any DriverConnection
    ) async throws {
        // The text of a view is unknown where the account may not see it.
        let isView = rules.map { $0.viewText != nil || $0.unknown?.contains("view_text") == true }
        size = try await .statistics(of: table, ifNone: isView == true ? .viewHoldsNoRows : .notGiven, on: connection)
        // Without the rules the number of rows tells: only a view that SQL
        // Server stores has one.
        isStored = isView.map { !$0 } ?? (size.rows != nil)
        key = isStored ? ReadingKey(of: detail, driver: driver, rules: rules) : nil
    }

    // MARK: SQLite

    fileprivate static func schemaVersion(on connection: any DriverConnection) async throws -> String? {
        do {
            return try await connection.introspector.schemaVersionToken(scope: .allUserSchemas)
        } catch DriverError.queryFailed {
            return nil
        }
    }

    /// More rows do not fit into a file of SQLite
    /// (https://www.sqlite.org/limits.html).
    private static let mostRowsOfSQLite: UInt64 = 20_000_000_000_000

    /// The statistics of the driver count the rows, so the size is estimated
    /// by the smallest and the largest number of a row instead.
    init(
        sqlite table: TableRef, detail: TableDetail, rules: TableRules?, driver: DriverID, dialect: any SQLDialect,
        on connection: any DriverConnection
    ) async throws {
        let entry = try await connection.allRows(
            "SELECT type, sql FROM sqlite_schema WHERE type IN ('table', 'view') AND name = \(dialect.stringLiteral(table.name))"
        ).first
        isStored = entry?.text(0) != "view"
        guard isStored else {
            key = nil
            size = TableSize(unknown: .viewHoldsNoRows)
            return
        }
        let definition = entry?.text(1).flatMap { SQLiteTableText($0) }
        // Nil for a virtual table and one without the number.
        let rowID = definition?.rowidName
        key = ReadingKey(of: detail, driver: driver, rowID: rowID, rules: rules, definition: definition)
        let statements = try ReadingStatements(
            TableReading(table: table, measures: []), columns: detail.columns, key: key, dialect: dialect, driver: driver
        )
        // The other numbers are those of a column, and stay.
        if rowID != nil, definition?.numberingColumn == nil {
            places = .numbers(schemaVersion: try await Self.schemaVersion(on: connection))
        }
        if let ask = statements.typeOfLargestKey() {
            endsWithBlob = try await connection.allRows(ask).first?.text(0) == "blob"
        }
        guard rowID != nil, let span = statements.span() else {
            size = TableSize(unknown: .notGiven)
            return
        }
        size = Self.size(from: try await connection.allRows(span.sql).first ?? [])
    }

    private static func size(from span: [BerryValue]) -> TableSize {
        if span.count == 2, span.allSatisfy(\.isNull) {
            return TableSize(rows: 0, evidence: Evidence(count: .exact, source: .emptyStorage))
        }
        guard let first = span.integer(0), let last = span.integer(1), first <= last else { return TableSize(unknown: .notGiven) }
        // The numbers can be far apart, as when an application makes them up.
        let width = UInt64(bitPattern: last &- first)
        guard width < mostRowsOfSQLite else { return TableSize(unknown: .notGiven) }
        return TableSize(rows: Int64(width) + 1, evidence: Evidence(count: .estimate))
    }

    // MARK: PostgreSQL

    /// The table and everything whose rows are read with it.
    fileprivate struct Relation {
        let table: TableRef
        let kind: String
        let isHeap: Bool
        let pages: Int64
        /// When the statistics were made.
        let pagesThen: Int64
        let isRoot: Bool
        let canBeSelected: Bool
        let hasRowSecurity: Bool
        let file: Int64?
        /// Whether it has rows of its own.
        var hasRows: Bool { kind == "r" || kind == "m" }

        init?(_ row: [BerryValue]) {
            guard let schema = row.text(0), let name = row.text(1), let kind = row.text(2), let pages = row.integer(4),
                  let pagesThen = row.integer(5)
            else { return nil }
            table = TableRef(database: schema, name: name)
            self.kind = kind
            self.pages = pages
            self.pagesThen = pagesThen
            isHeap = row.flag(3)
            isRoot = row.flag(6)
            canBeSelected = row.flag(7)
            hasRowSecurity = row.flag(8)
            file = row.integer(9)
        }
    }

    init(
        postgres table: TableRef, detail: TableDetail, version: String?, dialect: any SQLDialect, on connection: any DriverConnection
    ) async throws {
        let relations = try await Self.relations(of: table, dialect: dialect, on: connection)
        let root = relations.first { $0.isRoot }
        // A foreign partition is read by a query on the other server.
        isStored = root?.kind != "v" && !relations.contains { $0.kind == "f" }
        // Its statistics and its unique keys are of its own rows alone, and
        // the rows of the tables that inherit from it are read as well.
        let hasHeirs = root?.kind == "r" && relations.count > 1
        let known: TableSize = if hasHeirs {
            TableSize(unknown: .notGiven)
        } else {
            try await .statistics(of: table, ifNone: root?.kind == "v" ? .viewHoldsNoRows : .noStatistics, on: connection)
        }
        size = Self.isOutdated(known.rows, for: relations) ? TableSize(unknown: .noStatistics, bytes: known.bytes) : known
        guard isStored else {
            key = nil
            return
        }
        let version: String? = if let version { version } else {
            try await ServerVersion.read(on: connection, driver: .postgres)
        }
        let keyed = hasHeirs
            ? TableDetail(ref: detail.ref, columns: detail.columns, indexes: [], foreignKeys: [], uniqueKeys: [])
            : detail
        key = ReadingKey(of: keyed, driver: .postgres, version: version, pages: Self.pages(of: relations, rows: size.rows))
        if case .pages? = key { places = relations.places }
    }

    /// Whether a table that is small by its statistics is not by its pages.
    /// The number of rows is as old as the last ANALYZE, and that of the pages
    /// is the present one. The server itself expects as many rows on a page
    /// as there were then
    /// (https://www.postgresql.org/docs/current/row-estimation-examples.html).
    /// With more pages than rows most of the table is free space, which is
    /// read as well.
    ///
    /// The pages and not the bytes, which count long values that PostgreSQL
    /// keeps apart from the rows.
    private static func isOutdated(_ rows: Int64?, for relations: [Relation]) -> Bool {
        guard let rows, rows > 0, rows < ReadingLimits.smallTable else { return false }
        let pages = Double(relations.reduce(0) { $0 + $1.pages })
        let present = pages * (rowsPerPage(rows, relations) ?? 0)
        return max(present, pages) >= Double(ReadingLimits.smallTable)
    }

    /// When the statistics were made.
    private static func rowsPerPage(_ rows: Int64?, _ relations: [Relation]) -> Double? {
        let pages = relations.reduce(0) { $0 + max($1.pagesThen, 0) }
        return rows.flatMap { pages > 0 ? Double($0) / Double(pages) : nil }
    }

    /// Nil when the table has to be read under its own name.
    ///
    /// The condition on the pages names a column of the system. A login with
    /// rights on single columns has none on that one, and is refused
    /// (`ExecCheckOneRelPerms` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/executor/execMain.c),
    /// so the right has to be one on the whole table.
    ///
    /// PostgreSQL checks the rights and the row security of the table that a
    /// statement names, and ignores those of its parents
    /// (https://www.postgresql.org/docs/current/ddl-inherit.html). Read by
    /// itself, a partition could be refused, or give other rows than the table
    /// it belongs to.
    private static func pages(of relations: [Relation], rows: Int64?) -> PagesOfTable? {
        let kept = relations.filter(\.hasRows)
        guard !kept.isEmpty, !kept.contains(where: { !$0.isHeap }) else { return nil }
        guard !kept.contains(where: { !$0.canBeSelected }) else { return nil }
        if relations.count > 1, relations.contains(where: \.hasRowSecurity) { return nil }
        let perPage = rowsPerPage(rows, kept) ?? 0
        return PagesOfTable(
            parts: kept.map { PagesOfTable.Part(table: $0.table, pages: $0.pages) },
            rowsPerPage: perPage < 1 ? ReadingLimits.rowsPerPage : perPage
        )
    }

    /// The table and all that are below it.
    fileprivate static func relations(
        of table: TableRef, dialect: any SQLDialect, on connection: any DriverConnection
    ) async throws -> [Relation] {
        try await connection.allRows(relations(of: table, dialect: dialect)).compactMap(Relation.init)
    }

    /// The table is named as the statements that read it name it.
    private static func relations(of table: TableRef, dialect: any SQLDialect) -> String {
        """
        WITH RECURSIVE tree(id) AS (
            SELECT \(dialect.stringLiteral(dialect.qualifiedName(of: table)))::regclass::oid
            UNION
            SELECT i.inhrelid FROM tree JOIN pg_catalog.pg_inherits i ON i.inhparent = tree.id
        )
        SELECT n.nspname::text, c.relname::text, c.relkind::text, coalesce(a.amname = 'heap', false),
               CASE WHEN c.relkind IN ('r', 'm')
                    THEN pg_catalog.pg_relation_size(c.oid) / pg_catalog.current_setting('block_size')::bigint ELSE 0 END,
               CASE WHEN c.relkind IN ('r', 'm') THEN c.relpages::bigint ELSE 0 END,
               c.oid = \(dialect.stringLiteral(dialect.qualifiedName(of: table)))::regclass,
               pg_catalog.has_schema_privilege(n.oid, 'USAGE') AND pg_catalog.has_table_privilege(c.oid, 'SELECT'),
               pg_catalog.row_security_active(c.oid), pg_catalog.pg_relation_filenode(c.oid)::bigint
        FROM tree
        JOIN pg_catalog.pg_class c ON c.oid = tree.id
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        LEFT JOIN pg_catalog.pg_am a ON a.oid = c.relam
        ORDER BY c.oid
        """
    }
}

extension [Storage.Relation] {
    fileprivate var places: RowPlaces {
        .files(Dictionary(filter(\.hasRows).map { ($0.table, $0.file) }, uniquingKeysWith: { first, _ in first }))
    }
}
