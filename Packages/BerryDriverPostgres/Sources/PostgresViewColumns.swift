import BerryDriverKit

/// PostgreSQL keeps the query of a view as a tree in the `_RETURN` rule, with
/// the table and column that each column of the view comes from
/// (https://www.postgresql.org/docs/current/catalog-pg-rewrite.html). Reading
/// it plans and runs nothing, locks no table, and needs no right on the tables
/// behind the view.
///
/// The form of that tree is no documented interface. It is read only from the
/// versions it was checked with, and only when it has a column for each one of
/// the view.
extension PostgresIntrospector: ViewColumnReading {
    public func columns(ofView view: TableRef) async throws -> ViewColumns {
        do {
            return try await withCatalogReads { try await describe(view) }
        } catch {
            guard let gap = ViewColumns.gap(for: error, driver: .postgres) else { throw error }
            return ViewColumns(gap: gap)
        }
    }

    private func describe(_ view: TableRef) async throws -> ViewColumns {
        let rows = try await connection.queryAll(PostgresViewTree.statement(for: view)).requiring(columns: 5)
        let columns: [(name: String, column: PostgresViewTree.Column)]
        switch PostgresViewTree.answer(in: rows) {
        case .columns(let found): columns = found
        case .gap(let gap): return ViewColumns(gap: gap)
        }

        let sources = Set(columns.compactMap { $0.column.source })
        var steps: [PostgresViewTree.Source: ViewColumnStep] = [:], foreignTables: Set<TableRef> = []
        if !sources.isEmpty {
            for row in try await connection.queryAll(PostgresViewTree.statement(for: sources)).requiring(columns: 6) {
                guard let table = row.integer(0), let place = row.integer(1), let schema = row.text(2), let name = row.text(3),
                      let column = row.text(4) else { throw DriverError.incompleteCatalogAnswer }
                let source = TableRef(database: schema, name: name)
                steps[.init(table: table, place: place)] = ViewColumnStep(table: source, column: column)
                if row.text(5) == "f" { foreignTables.insert(source) }
            }
        }
        return ViewColumns(placed: columns.map { name, column in
            guard let source = column.source else { return (name, .noSingleColumn) }
            return (name, steps[source].map(ViewColumns.Origin.column) ?? .notKnown(.notGiven))
        }, foreignTables: foreignTables)
    }
}

/// The columns in the text form of a stored query.
enum PostgresViewTree {
    /// A column by the numbers of the catalog.
    struct Source: Hashable {
        let table: Int64
        let place: Int64
    }

    struct Column: Equatable {
        /// Its place in the view, from 1.
        let place: Int64
        /// Nil for an expression and for a column of a UNION.
        let source: Source?
    }

    /// What `statement(for:)` tells of a view.
    enum Answer {
        case columns([(name: String, column: Column)])
        case gap(RoutineGap)
    }

    /// Checked with 12.22, 13.23, 14.25, 15.20, 16.16, 17.12, 18.7 and 19.0.
    /// A compatible server says one of these versions too, and its tree is
    /// then refused by `columns(in:)` or read the same way.
    private static let knownVersions: Set<Int64> = [12, 13, 14, 15, 16, 17, 18, 19]

    static func isKnown(version: Int64) -> Bool { knownVersions.contains(version / 10_000) }

    /// - Parameter rows: none for a view that is gone, or has no column.
    static func answer(in rows: [[BerryValue]]) -> Answer {
        guard let first = rows.first else { return .gap(.notGiven) }
        guard let version = first.integer(0), isKnown(version: version) else { return .gap(.notSupported) }
        if let bytes = first.integer(3), bytes > mostBytes { return .gap(.tooLong(bytes: Int(bytes))) }
        let names = rows.compactMap { $0.text(2) }
        guard names.count == rows.count, let text = first.text(4) else { return .gap(.notGiven) }
        // The server gave the tree, and its form is another one.
        guard let columns = columns(in: text), columns.map(\.place) == rows.map({ $0.integer(1) ?? 0 }) else { return .gap(.notSupported) }
        return .columns(zip(names, columns).map { (name: $0, column: $1) })
    }

    /// The tree of a view of a few columns has 4 to 5 kB.
    static let mostBytes: Int64 = 4 << 20

    /// One statement for the columns and the tree, so that both are of the
    /// same view when somebody replaces it meanwhile.
    static func statement(for view: TableRef) -> String {
        let dialect = PostgresDialect()
        return """
            SELECT pg_catalog.current_setting('server_version_num')::bigint, a.attnum::bigint, a.attname::text,
                   CASE WHEN a.attnum = 1 THEN pg_catalog.octet_length(r.ev_action::text)::bigint END,
                   CASE WHEN a.attnum = 1 AND pg_catalog.octet_length(r.ev_action::text) <= \(mostBytes) THEN r.ev_action::text END
            FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_catalog.pg_rewrite r ON r.ev_class = c.oid AND r.rulename = '_RETURN'
            JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
            WHERE n.nspname = \(dialect.stringLiteral(view.database ?? "public")) AND c.relname = \(dialect.stringLiteral(view.name))
              AND c.relkind IN ('v', 'm')
            ORDER BY a.attnum
            """
    }

    static func statement(for sources: Set<Source>) -> String {
        let pairs = sources.sorted { ($0.table, $0.place) < ($1.table, $1.place) }.map { "(\($0.table), \($0.place))" }
        return """
            SELECT a.attrelid::bigint, a.attnum::bigint, n.nspname::text, c.relname::text, a.attname::text, c.relkind::text
            FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE (a.attrelid, a.attnum) IN (\(pairs.joined(separator: ", ")))
            """
    }

    /// The result columns of the outermost query, in their order. Nil for a
    /// text that is not understood: never a part of them.
    ///
    /// `resname` is not compared with the name of the column: ALTER VIEW …
    /// RENAME COLUMN changes the name in `pg_attribute` and leaves the tree,
    /// so PostgreSQL itself takes the names from there (`get_target_list` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/utils/adt/ruleutils.c).
    static func columns(in text: String) -> [Column]? {
        var reader = Reader(text)
        // Without recursion, since an expression can be nested without limit.
        var open: [UInt8] = []
        var field: String?
        var fields: [String: String] = [:]
        var isInList = false, hasList = false
        var columns: [Column] = []
        /// The query in the list of queries, and an entry in its target list.
        let query = 2, entry = 4
        while let token = reader.next() {
            switch token {
            case .open(let bracket):
                open.append(bracket)
                if open.count == query {
                    guard bracket == UInt8(ascii: "{"), !hasList, reader.next() == Token.word("QUERY") else { return nil }
                } else if open.count == query + 1, field == ":targetList" {
                    guard bracket == UInt8(ascii: "("), !hasList else { return nil }
                    (isInList, hasList) = (true, true)
                } else if isInList, open.count == entry {
                    guard bracket == UInt8(ascii: "{"), reader.next() == Token.word("TARGETENTRY") else { return nil }
                    (field, fields) = (nil, [:])
                }
            case .close(let bracket):
                guard let last = open.popLast(), (last == UInt8(ascii: "(")) == (bracket == UInt8(ascii: ")")) else { return nil }
                if open.count == query {
                    (field, isInList) = (nil, false)
                } else if isInList, open.count == entry {
                    field = nil
                } else if isInList, open.count == entry - 1 {
                    guard let isJunk = fields[":resjunk"], isJunk == "true" || isJunk == "false" else { return nil }
                    // What the query only sorts or groups by.
                    if isJunk == "true" { continue }
                    guard let column = resultColumn(fields) else { return nil }
                    columns.append(column)
                }
            case .word(let word):
                guard open.count == query || (isInList && open.count == entry) else { continue }
                if let name = field {
                    fields[name] = word
                    field = nil
                } else {
                    guard word.hasPrefix(":") else { return nil }
                    field = word
                }
            }
        }
        guard open.isEmpty, hasList, !columns.isEmpty else { return nil }
        return columns
    }

    private static func resultColumn(_ fields: [String: String]) -> Column? {
        func number(_ name: String) -> Int64? { fields[name].flatMap { Int64($0) } }
        guard let place = number(":resno"), let table = number(":resorigtbl"), let origin = number(":resorigcol") else { return nil }
        return Column(place: place, source: table == 0 || origin == 0 ? nil : Source(table: table, place: origin))
    }

    private enum Token: Equatable { case open(UInt8), close(UInt8), word(String) }

    /// Splits as the server does: at blanks and brackets, and a backslash
    /// takes the meaning from the character behind it (`pg_strtok` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/nodes/read.c).
    private struct Reader {
        private let bytes: [UInt8]
        private var index = 0

        init(_ text: String) { bytes = Array(text.utf8) }

        private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x09 }

        private static func bracket(_ byte: UInt8) -> Token? {
            switch byte {
            case UInt8(ascii: "("), UInt8(ascii: "{"): .open(byte)
            case UInt8(ascii: ")"), UInt8(ascii: "}"): .close(byte)
            default: nil
            }
        }

        mutating func next() -> Token? {
            while index < bytes.count, Self.isBlank(bytes[index]) { index += 1 }
            guard index < bytes.count else { return nil }
            if let bracket = Self.bracket(bytes[index]) {
                index += 1
                return bracket
            }
            let start = index
            while index < bytes.count, !Self.isBlank(bytes[index]), Self.bracket(bytes[index]) == nil {
                index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
            }
            index = min(index, bytes.count)
            return .word(String(decoding: bytes[start..<index], as: UTF8.self))
        }
    }
}
