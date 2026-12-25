import BerryDriverKit

/// The pairs of columns that a statement joins tables by. Only what is
/// written with the name or the alias of a table counts, because a column
/// that stands alone can belong to any of them.
public struct StatementJoins: Sendable {
    public struct Side: Sendable, Hashable {
        public let table: TableRef
        public let column: String
    }

    public private(set) var pairs: [(Side, Side)] = []

    /// - Parameter names: the tables that a name can stand for.
    public init(in sql: String, among names: TableNames, driver: DriverID) {
        for statement in SQLLexer.lex(sql, driver: driver).statements {
            var parser = SourceParser(tokens: statement.tokens, source: sql)
            parser.parse()
            var tables: [String: TableRef?] = [:]
            for source in parser.sources {
                var table: TableRef?
                if case .object = source.kind { table = names.table(source.path) }
                let name = (source.alias ?? source.name).lowercased()
                // One alias for two tables, in two subqueries.
                if let known = tables[name], known != table { table = nil }
                tables[name] = .some(table)
            }
            let reader = Reader(tokens: statement.tokens, source: sql, tables: tables.compactMapValues { $0 })
            pairs += reader.comparisons
            // `USING` has a column of the table before, which is only known
            // where there is no third one.
            let joined = parser.sources.compactMap { source -> TableRef? in
                if case .object = source.kind { names.table(source.path) } else { nil }
            }
            if joined.count == 2, parser.sources.count == 2 {
                pairs += reader.columnsInUsing.map { (Side(table: joined[0], column: $0), Side(table: joined[1], column: $0)) }
            }
        }
    }

    private struct Reader {
        let tokens: [SQLToken]
        let source: String
        let tables: [String: TableRef]

        /// Each `a.x = b.y` that stands for itself, and not in the SET of an
        /// UPDATE, where it gives a value.
        var comparisons: [(Side, Side)] {
            var found: [(Side, Side)] = []
            var isAssigning = false
            for index in tokens.indices {
                switch word(at: index) {
                case "SET": isAssigning = true
                case "WHERE", "FROM", "ON": isAssigning = false
                default: break
                }
                guard !isAssigning, isPunctuation("=", at: index), let left = side(endingAt: index - 1), let right = side(startingAt: index + 1),
                      left != right else { continue }
                found.append((left, right))
            }
            return found
        }

        var columnsInUsing: [String] {
            var columns: [String] = []
            for index in tokens.indices where word(at: index) == "USING" && isPunctuation("(", at: index + 1) {
                var next = index + 2
                while let column = name(at: next) {
                    columns.append(column)
                    next += isPunctuation(",", at: next + 1) ? 2 : tokens.count
                }
            }
            return columns
        }

        /// `schema.table.column` is read from its end.
        private func side(endingAt index: Int) -> Side? {
            guard let column = name(at: index), isPunctuation(".", at: index - 1), let owner = name(at: index - 2),
                  let table = tables[owner.lowercased()] else { return nil }
            var start = index - 2
            while isPunctuation(".", at: start - 1), name(at: start - 2) != nil { start -= 2 }
            guard isEdge(start - 1, "(") else { return nil }
            return Side(table: table, column: column)
        }

        private func side(startingAt index: Int) -> Side? {
            var end = index
            while name(at: end) != nil, isPunctuation(".", at: end + 1), name(at: end + 2) != nil { end += 2 }
            guard end > index, let column = name(at: end), let owner = name(at: end - 2), let table = tables[owner.lowercased()],
                  isEdge(end + 1, ")") else { return nil }
            return Side(table: table, column: column)
        }

        /// Whether nothing at the place goes on with the expression, as in
        /// `a.x = b.y + 1`.
        private func isEdge(_ index: Int, _ parenthesis: Unicode.Scalar) -> Bool {
            guard tokens.indices.contains(index), case .punctuation(let scalar) = tokens[index].kind else { return true }
            return scalar == parenthesis || scalar == ";" || scalar == ","
        }

        private func isPunctuation(_ scalar: Unicode.Scalar, at index: Int) -> Bool {
            tokens.indices.contains(index) && tokens[index].kind == .punctuation(scalar)
        }

        private func word(at index: Int) -> String? {
            tokens[index].kind == .word ? tokens[index].text(in: source).uppercased() : nil
        }

        private func name(at index: Int) -> String? {
            guard tokens.indices.contains(index) else { return nil }
            switch tokens[index].kind {
            case .word: return tokens[index].text(in: source)
            case .quotedIdentifier: return SQLStatementClassifier.unquoted(tokens[index].text(in: source))
            default: return nil
            }
        }
    }
}
