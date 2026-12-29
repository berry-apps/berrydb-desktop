import BerryDriverKit

/// SQLite knows the table and column behind each result column of a statement
/// that it has compiled (https://www.sqlite.org/c3ref/column_database_name.html).
/// The statement is never stepped, so the view does not run.
///
/// For a UNION it names the column of the last branch alone (3.54.0), also
/// from a view or a subquery inside. The names of its other branches would be
/// missing without a word, so a UNION is looked for in the texts.
extension SQLiteIntrospector: ViewColumnReading {
    public func columns(ofView view: TableRef) async throws -> ViewColumns {
        do {
            return try await describe(view.name)
        } catch {
            guard let gap = ViewColumns.gap(for: error, driver: .sqlite) else { throw error }
            return ViewColumns(gap: gap)
        }
    }

    private func describe(_ view: String) async throws -> ViewColumns {
        var tables: Set<String> = [], texts: [String: String] = [:]
        for row in try await connection.queryAll(SQLiteViewText.listSQL).requiring(columns: 3) {
            guard let name = row.text(1) else { throw DriverError.incompleteCatalogAnswer }
            tables.insert(name)
            if row.text(0) == "view" { texts[name] = row.text(2) ?? "" }
        }
        guard texts[view] != nil else { return ViewColumns(gap: .notGiven) }
        let quoted = SQLiteDriver.dialect.quoteIdentifier(view)
        let names = try await connection.queryAll("PRAGMA main.table_info(\(quoted))").compactMap { $0.text(1) }
        guard !names.isEmpty else { return ViewColumns(gap: .notGiven) }
        let union = SQLiteViewText.union(in: view, among: texts)
        if union == .outermost { return ViewColumns(placed: names.map { ($0, .noSingleColumn) }, isFoundInText: true) }

        let origins = try await connection.describe("SELECT * FROM main.\(quoted)")
        guard origins.count == names.count else { return ViewColumns(gap: .notGiven) }
        return ViewColumns(placed: zip(names, origins).map { name, origin in
            guard let origin else { return (name, .noSingleColumn) }
            // A function that is read like a table is none of the file.
            guard union == .none, tables.contains(origin.table) else { return (name, .notKnown(.columnsNotResolved)) }
            return (name, .column(ViewColumnStep(table: TableRef(name: origin.table), column: origin.column)))
        })
    }
}

enum SQLiteViewText {
    static let listSQL = "SELECT type, name, CASE type WHEN 'view' THEN sql END FROM main.sqlite_schema WHERE type IN ('table', 'view')"

    enum Union {
        case none
        /// The view itself is one.
        case outermost
        /// Somewhere in the text, or in a view that it can read.
        case inside
    }

    /// - Parameter texts: the statement that made each view, by its name.
    static func union(in view: String, among texts: [String: String]) -> Union {
        // SQLite compares names without regard to the case of ASCII letters.
        let views = Dictionary(texts.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $0 + " " + $1 })
        var seen: Set<String> = [view.lowercased()], waiting = [view.lowercased()]
        var found = Union.none
        while let name = waiting.popLast() {
            let text = name == view.lowercased() ? texts[view] ?? "" : views[name] ?? ""
            // Nothing is known of a view without its text.
            if text.isEmpty { found = .inside }
            var depth = 0
            for token in CatalogToken.all(in: text) {
                switch token.kind {
                case .symbol: depth += token.text == "(" ? 1 : token.text == ")" ? -1 : 0
                case .comment: break
                case .word, .string, .quotedName:
                    if token.isWord("union") || token.isWord("intersect") || token.isWord("except") {
                        if depth == 0, name == view.lowercased() { return .outermost }
                        found = .inside
                    }
                    let named = token.name.lowercased()
                    if views[named] != nil, seen.insert(named).inserted { waiting.append(named) }
                }
            }
        }
        return found
    }
}
