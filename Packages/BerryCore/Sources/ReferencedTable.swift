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
    private let detail: TableDetail
    var readingLane = BoundedReader.Surroundings()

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
        self.detail = detail
        let names = Set(referenced.map { $0.lowercased() })
        let others = detail.columns.filter { !names.contains($0.name.lowercased()) && !BinaryText.isBinary($0.declaredType) }
        columns = others.map(\.name)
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
    /// The first statement finds a key by its index, and waits for no reading.
    /// `onKeyFound` is given what it found, if anything, before the second one
    /// is sent, and those rows are the first of the page that is returned. The
    /// second reads until the page is full, which on a large table can be all
    /// of it, so it takes its turn among the readings, on a connection that a
    /// server can refuse; only the first rows of all come from the index of
    /// the key. Each has the time `timeout`. `onWait` is told true when the
    /// second waits for its turn, and false once it has it.
    public func rows(
        matching text: String, current: [BerryValue] = [], showing shown: [String], on session: Session,
        through router: PlanRouter, timeout: Duration = PlanRouter.searchTimeout,
        onKeyFound: @Sendable (Page) async -> Void = { _ in }, onWait: @escaping @Sendable (Bool) -> Void = { _ in }
    ) async throws -> Page {
        let search = self.search(showing: shown)
        let sql = statements(matching: text, current: current, showing: shown, session: session)
        var exact: [[BerryValue]] = [], found: [[BerryValue]] = []
        if let statement = sql.exact {
            do {
                exact = try await search.rows(of: statement, on: session, lane: .interactive(through: router), within: timeout)
            } catch is ValuesNotSendable where text.isEmpty {
                // The first rows are read without a value.
            }
        }
        if !text.isEmpty {
            let page = self.page(exact: exact, found: [])
            if !page.rows.isEmpty { await onKeyFound(page) }
        }
        if let statement = sql.search {
            let lane: RowSearch.Lane = text.isEmpty ? .interactive(through: router) : .reading
            found = try await search.rows(
                of: statement, orOf: sql.byColumn, on: session, lane: lane, within: timeout, onWait: onWait
            )
        }
        return page(exact: exact, found: found)
    }

    /// A row whose key cannot be written is not offered, and still tells that
    /// there are more.
    private func page(exact: [[BerryValue]], found: [[BerryValue]]) -> Page {
        func offered(_ rows: [[BerryValue]]) -> [Row] {
            rows.map(row).filter { $0.key.allSatisfy(ReadValueExactness.canBeWrittenBack) }
        }
        let first = offered(exact)
        let rows = first + offered(found).filter { row in !first.contains { $0.key == row.key } }
        return Page(
            rows: Array(rows.prefix(Self.pageSize)), exactCount: min(first.count, Self.pageSize),
            hasMore: max(exact.count, found.count, rows.count) > Self.pageSize
        )
    }

    private func row(_ values: [BerryValue]) -> Row {
        Row(key: Array(values.prefix(referenced.count)), shown: Array(values.dropFirst(referenced.count)))
    }

    private func search(showing shown: [String]) -> RowSearch {
        var search = RowSearch(table, columns: detail.columns, showing: referenced + shown, sortedBy: referenced)
        search.readingLane = readingLane
        return search
    }

    func statements(
        matching text: String, current: [BerryValue], showing shown: [String], session: Session
    ) -> (exact: ReadingStatement?, search: ReadingStatement?, byColumn: [ReadingStatement]) {
        let search = self.search(showing: shown), dialect = session.dialect, driver = session.config.driver
        // One more than is shown tells whether there are more.
        let atMost = Self.pageSize + 1
        func statement(_ match: RowSearch.Match, in names: [String]) -> ReadingStatement? {
            search.statement(match, in: names, atMost: atMost, dialect: dialect, driver: driver)
        }
        if !text.isEmpty {
            let columns = [searched] + shown
            return (
                statement(.equal(text), in: [searched]), statement(.contains(text), in: columns),
                search.statements(.contains(text), inEachOf: columns, atMost: atMost, dialect: dialect, driver: driver)
            )
        }
        let isSet = current.count == referenced.count && !current.contains(where: \.isNull)
        let key = Dictionary(zip(referenced, current)) { first, _ in first }
        let exact = isSet ? search.statement(for: key, atMost: atMost, dialect: dialect, driver: driver) : nil
        return (exact, statement(.anything, in: []), [])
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
