import Foundation

/// The rules of a SQLite file's tables, which libSQL keeps in the same
/// catalog. The pragmas tell neither a check nor the expression of a column
/// or an index, so those come from the statement in `sqlite_schema`
/// (https://www.sqlite.org/schematab.html).
package struct SQLiteRules: Sendable {
    private let query: SQLiteKeys.Query
    private let dialect: any SQLDialect

    package init(dialect: any SQLDialect, query: @escaping SQLiteKeys.Query) {
        self.dialect = dialect
        self.query = query
    }

    package func rules(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        let names = refs.map { dialect.stringLiteral($0.name) }.joined(separator: ", ")
        var tables: [String: TableRules] = [:]
        for row in try await query("SELECT type, name, sql FROM sqlite_schema WHERE type IN ('table', 'view') AND name IN (\(names))") {
            guard let name = row.text(1) else { continue }
            tables[name.spelledOut] = Self.rules(isView: row.text(0) == "view", sql: row.text(2))
        }
        // `coll` and `desc` are those of the index, `cid` is -2 for an
        // expression (https://www.sqlite.org/pragma.html#pragma_index_xinfo).
        // An index of a constraint has no statement.
        let rows = try await query(
            """
            SELECT m.tbl_name, l.name, l."unique", l.origin, m.sql, x.name, x.cid, x."desc", x.coll
            FROM sqlite_schema m JOIN pragma_index_list(m.tbl_name) l ON l.name = m.name JOIN pragma_index_xinfo(l.name) x
            WHERE m.type = 'index' AND m.tbl_name IN (\(names)) AND x.key = 1
            ORDER BY m.tbl_name, l.name, x.seqno
            """
        )
        var indexes: [(table: String, index: TableRules.Index, text: IndexText?)] = []
        for row in rows {
            guard let table = row.text(0)?.spelledOut, let name = row.text(1) else { continue }
            if indexes.last?.table != table || indexes.last?.index.name != name {
                let text = row.text(4).flatMap(IndexText.init)
                var index = TableRules.Index(name: name, method: nil, isUnique: row.integer(2) == 1)
                index.filter = text?.filter
                indexes.append((table, index, text))
            }
            let place = indexes.count - 1
            let written = indexes[place].text?.parts.dropFirst(indexes[place].index.parts.count).first
            var options: [String] = []
            if let collation = row.text(8), collation.uppercased() != "BINARY" { options.append("COLLATE \(collation)") }
            if row.integer(7) == 1 { options.append("DESC") }
            indexes[place].index.parts.append(.init(
                row.text(5) ?? written ?? "", isExpression: row.text(5) == nil,
                options: options.isEmpty ? nil : options.joined(separator: " ")
            ))
        }
        for entry in indexes { tables[entry.table]?.indexes.append(entry.index) }
        var result: [TableRef: TableRules] = [:]
        for ref in refs { result[ref] = tables[ref.name.spelledOut] }
        return result
    }

    static func rules(isView: Bool, sql: String?) -> TableRules {
        if isView { return TableRules(viewText: sql, unknown: sql == nil ? ["view_text"] : nil) }
        // The module of a virtual table decides what it has, by its name and
        // arguments.
        if let sql, sql.range(of: #"^\s*CREATE\s+VIRTUAL\s"#, options: [.regularExpression, .caseInsensitive]) != nil {
            let tokens = CatalogToken.all(in: sql)
            guard let using = tokens.firstIndex(where: { $0.isWord("USING") }) else { return TableRules(unknown: ["options"]) }
            var rules = TableRules()
            rules.options = [tokens[using...].sourceText]
            return rules
        }
        guard let sql, let text = CreateTableText(sql, quotesNames: false) else {
            return TableRules(unknown: ["columns", "constraints", "options"])
        }
        var rules = TableRules()
        rules.options = Self.options(ofTable: sql)
        for item in text.items {
            switch item {
            case .column(let column):
                let (facts, constraints) = Self.rules(of: column)
                if !facts.isPlain { rules.columns.append(facts) }
                rules.constraints += constraints
            case .other(let name, let keyword, let text):
                let kind: TableRules.Constraint.Kind? = switch keyword {
                case "PRIMARY": .primaryKey
                case "UNIQUE": .unique
                case "CHECK": .check
                default: nil
                }
                guard let kind else { continue }
                // `PRIMARY KEY (a, b DESC)`: each part begins with its column.
                let columns = kind == .check ? nil : IndexText(list: CatalogToken.all(in: text))?.columns
                rules.constraints.append(.init(name: name, kind: kind, columns: columns, definition: text))
            }
        }
        return rules
    }

    /// The words behind the list of columns
    /// (https://www.sqlite.org/syntax/table-options.html).
    private static func options(ofTable sql: String) -> [String]? {
        let tokens = CatalogToken.all(in: sql).filter { $0.kind != .comment }
        guard let open = tokens.firstIndex(where: { $0.text == "(" }) else { return nil }
        var depth = 0
        let end = tokens[open...].firstIndex { token in
            if token.text == "(" { depth += 1 }
            if token.text == ")" { depth -= 1 }
            return depth == 0
        }
        guard let end else { return nil }
        let words = tokens[(end + 1)...]
        var options: [String] = []
        if words.contains(where: { $0.isWord("STRICT") }) { options.append("STRICT") }
        if words.contains(where: { $0.isWord("ROWID") }) { options.append("WITHOUT ROWID") }
        return options.isEmpty ? nil : options
    }

    private static func rules(of column: ColumnClauses) -> (TableRules.Column, [TableRules.Constraint]) {
        var facts = TableRules.Column(name: column.name)
        facts.collation = column.value(of: .collation)
        if let generation = column.generation {
            facts.expression = generation.expression
            facts.generation = generation.isStored ? .stored : .virtual
        }
        var constraints: [TableRules.Constraint] = []
        var name: String?
        for clause in column.clauses {
            let value = CatalogToken.all(in: clause.value)
            switch clause.kind {
            case .other("CONSTRAINT"):
                name = value.first?.name
                continue
            case .other("PRIMARY"):
                if value.contains(where: { $0.isWord("AUTOINCREMENT") }) { facts.identity = "AUTOINCREMENT" }
                constraints.append(.init(name: name, kind: .primaryKey, columns: [column.name], definition: clause.text))
            case .other("UNIQUE"):
                constraints.append(.init(name: name, kind: .unique, columns: [column.name], definition: clause.text))
            case .other("CHECK"):
                constraints.append(.init(name: name, kind: .check, columns: [column.name], definition: clause.text))
            default: break
            }
            name = nil
        }
        return (facts, constraints)
    }

    /// The parts and the condition of a CREATE INDEX statement.
    struct IndexText {
        let parts: [String]
        /// The first name of each part.
        let columns: [String]
        let filter: String?

        init?(_ sql: String) {
            let tokens = CatalogToken.all(in: sql)
            guard let on = tokens.firstIndex(where: { $0.isWord("ON") }) else { return nil }
            self.init(list: Array(tokens[on...]))
        }

        init?(list tokens: [CatalogToken]) {
            guard let open = tokens.firstIndex(where: { $0.text == "(" }) else { return nil }
            var parts: [String] = []
            var depth = 0
            var start = open + 1
            var end: Int?
            for index in open..<tokens.count where end == nil {
                switch tokens[index].text {
                case "(": depth += 1
                case ")":
                    depth -= 1
                    if depth == 0 {
                        parts.append(Self.expression(tokens[start..<index]))
                        end = index
                    }
                case "," where depth == 1:
                    parts.append(Self.expression(tokens[start..<index]))
                    start = index + 1
                default: break
                }
            }
            guard let end else { return nil }
            self.parts = parts
            columns = parts.map { CatalogToken.all(in: $0).first?.name ?? "" }
            let rest = tokens[(end + 1)...]
            filter = rest.first?.isWord("WHERE") == true ? rest.dropFirst().sourceText : nil
        }

        /// Without the order, which the catalog has.
        private static func expression(_ tokens: ArraySlice<CatalogToken>) -> String {
            let ordered = tokens.last.map { $0.isWord("DESC") || $0.isWord("ASC") } ?? false
            return (ordered ? tokens.dropLast() : tokens).sourceText
        }
    }
}
