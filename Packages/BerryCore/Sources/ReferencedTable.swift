import BerryDriverKit
import Foundation

/// The table that the foreign key of a column refers to, and the search of
/// its rows for another one to refer to.
public struct ReferencedTable: Sendable {
    public struct Row: Equatable, Sendable {
        /// The values for `keyColumns`, in their order.
        public let key: [BerryValue]
        /// The values of the columns that were asked for.
        public let shown: [BerryValue]
    }

    public struct Page: Equatable, Sendable {
        public let rows: [Row]
        /// How many of the first rows have the very key that was searched.
        public let exactCount: Int
        public let hasMore: Bool

        public init(rows: [Row] = [], exactCount: Int = 0, hasMore: Bool = false) {
            self.rows = rows
            self.exactCount = exactCount
            self.hasMore = hasMore
        }
    }

    public static let pageSize = 50
    /// More columns make the lines of the list too long to be read.
    static let mostProposed = 3

    public let table: TableRef
    /// All columns of the foreign key, in the table that has it.
    public let keyColumns: [String]
    /// The one of them that a typed key belongs to.
    public let searchedIndex: Int
    /// The columns that can be shown beside the key.
    public let columns: [String]
    /// Those that are shown until others are chosen.
    public let proposed: [String]
    private let referenced: [String]
    private var searched: String { referenced[searchedIndex] }
    private let changes: ChangeSet
    private let textColumns: Set<String>

    /// The foreign key by which `column` is filled. Of two, the one with fewer
    /// columns changes less of the row. One whose parent the catalog does not
    /// name, or that is matched by range, says no value for a cell, and one with
    /// hidden columns does not say the row.
    static func key(of column: String, in keys: [ForeignKeyConstraint]) -> ForeignKeyConstraint? {
        keys.filter { key in
            let isKnown = key.pairs.allSatisfy { $0.referencedColumn != nil }
            let hasColumn = key.pairs.contains { $0.column.caseInsensitiveCompare(column) == .orderedSame }
            return isKnown && hasColumn && key.isWhole && !key.matchesPeriod && key.target != ForeignKeyConstraint.unknownTarget
        }
        .min { $0.pairs.count < $1.pairs.count }
    }

    init?(_ key: ForeignKeyConstraint, by column: String, detail: TableDetail) {
        let referenced = key.pairs.compactMap(\.referencedColumn)
        guard let index = key.pairs.firstIndex(where: { $0.column.caseInsensitiveCompare(column) == .orderedSame }),
              referenced.count == key.pairs.count
        else { return nil }
        table = detail.ref
        keyColumns = key.pairs.map(\.column)
        self.referenced = referenced
        searchedIndex = index
        changes = ChangeSet(table: detail.ref, columns: detail.columns)
        let names = Set(referenced.map { $0.lowercased() })
        let others = detail.columns.filter { !names.contains($0.name.lowercased()) && !BinaryText.isBinary($0.declaredType) }
        columns = others.map(\.name)
        textColumns = Set(detail.columns.filter { Self.isText($0.declaredType) }.map { $0.name.lowercased() })
        proposed = Self.proposal(from: others.filter { Self.isText($0.declaredType) }.map(\.name))
    }

    /// Whether every engine compares the type with `LIKE`. PostgreSQL has no
    /// such operator for an enum.
    static func isText(_ type: String) -> Bool {
        let name = ReadValueExactness.typeName(type)
        guard !name.hasSuffix("[]") else { return false }
        return ["char", "text", "clob", "string"].contains(where: name.contains) || ["name", "sysname"].contains(name)
    }

    /// The columns by which people name a row, the clearest first; without
    /// any, the first text.
    static func proposal(from texts: [String]) -> [String] {
        func rank(_ column: String) -> Int? {
            let name = column.lowercased()
            if ["name", "title", "label"].contains(name) { return 0 }
            if name.hasSuffix("name") || name.hasSuffix("title") { return 1 }
            return ["email", "code", "description", "slug", "sku"].contains(name) ? 2 : nil
        }
        let ranked = texts.enumerated().compactMap { index, column in rank(column).map { (rank: $0, index: index, column: column) } }
        let sorted = ranked.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
        return sorted.isEmpty ? Array(texts.prefix(1)) : sorted.prefix(mostProposed).map(\.column)
    }

    /// The rows whose key is `text`, then those with `text` in the key or in
    /// one of `shown`; without a text, the row with the key `current` and the
    /// first ones.
    ///
    /// The first statement finds a key by its index. The second reads until
    /// the page is full, which on a large table can be all of it, so it runs
    /// on a connection of its own and has a time limit. Neither is recorded
    /// in the history.
    public func rows(
        matching text: String, current: [BerryValue] = [], showing shown: [String], on session: Session,
        through router: PlanRouter, timeout: Duration = PlanRouter.searchTimeout
    ) async throws -> Page {
        let session = session.requiring(database: table.catalog)
        let sql = statements(matching: text, current: current, showing: shown, session: session)
        let read = try await router.rows(of: [sql.exact, sql.search].compactMap { $0 }, on: session, timeout: timeout)
        // A row whose key cannot be written is not offered, and still tells
        // that there are more.
        let isFull = read.contains { $0.count > Self.pageSize }
        let pages = read.map { $0.map(row).filter { $0.key.allSatisfy(ReadValueExactness.canBeWrittenBack) } }
        let exact = sql.exact == nil ? [] : pages.first ?? []
        let found = sql.search == nil ? [] : pages.last ?? []
        let rows = exact + found.filter { row in !exact.contains { $0.key == row.key } }
        return Page(
            rows: Array(rows.prefix(Self.pageSize)), exactCount: min(exact.count, Self.pageSize),
            hasMore: isFull || rows.count > Self.pageSize
        )
    }

    private func row(_ values: [BerryValue]) -> Row {
        Row(key: Array(values.prefix(referenced.count)), shown: Array(values.dropFirst(referenced.count)))
    }

    /// Whether the server compares the key with `text`. Several refuse a text
    /// that is no value of the column's type, and the search with it.
    private func canCompare(_ text: String, driver: DriverID) -> Bool {
        let type = changes.catalogType(of: searched) ?? ""
        if textColumns.contains(searched.lowercased()) || driver == .sqlite || driver == .libsql { return true }
        let input = CellInput(catalogType: type, driver: driver)
        if input != .text { return (try? input.sent(text)) != nil }
        return ["uuid", "uniqueidentifier"].contains(ReadValueExactness.typeName(type)) && UUID(uuidString: text) != nil
    }

    func statements(
        matching text: String, current: [BerryValue], showing shown: [String], session: Session
    ) -> (exact: String?, search: String?) {
        let dialect = session.dialect
        func select(_ condition: String?) -> String {
            let columns = (referenced + shown).map(dialect.quoteIdentifier).joined(separator: ", ")
            let filter = condition.map { " WHERE \($0)" } ?? ""
            let order = referenced.map(dialect.quoteIdentifier).joined(separator: ", ")
            // One more than is shown tells whether there are more.
            return "SELECT \(columns) FROM \(dialect.qualifiedName(of: table))\(filter) ORDER BY \(order) \(dialect.limitClause(Self.pageSize + 1))"
        }
        if text.isEmpty {
            let isSet = current.count == referenced.count && !current.contains(where: \.isNull)
            let key = Dictionary(zip(referenced, current)) { first, _ in first }
            return (isSet ? select(changes.whereClause(pk: key, dialect: dialect)) : nil, select(nil))
        }
        let value = ColumnText(catalogType: changes.catalogType(of: searched)).typed(text) ?? .text(text)
        let exact = canCompare(text, driver: session.config.driver) ? select(changes.whereClause(pk: [searched: value], dialect: dialect)) : nil
        // PostgreSQL's LIKE tells capital letters apart.
        let like = session.config.driver == .postgres ? "ILIKE" : "LIKE"
        let texts = ([searched] + shown).filter { textColumns.contains($0.lowercased()) }
        let conditions = texts.compactMap { column in
            dialect.likePattern(text, match: .contains).map { "\(dialect.quoteIdentifier(column)) \(like) \($0)" }
        }
        return (exact, conditions.isEmpty ? nil : select(conditions.joined(separator: " OR ")))
    }
}

extension SchemaCatalog {
    /// Nil when no foreign key says what `column` refers to.
    public func referencedTable(by column: String, of table: TableRef) async throws -> ReferencedTable? {
        let source = TableRef(database: table.database, name: table.name)
        let keys = try await read(table.catalog) { try await $0.foreignKeyConstraints(.from([source])) }
        guard let key = ReferencedTable.key(of: column, in: keys) else { return nil }
        let target = TableRef(database: key.target.database, name: key.target.name, catalog: table.catalog)
        return ReferencedTable(key, by: column, detail: try await tableDetail(target))
    }
}
