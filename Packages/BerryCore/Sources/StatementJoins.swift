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
    /// Those of `pairs` that one condition has for the same two sources, where
    /// each of them has to hold: the columns of one row then belong to those of
    /// one other row. Two sources can be one table under two aliases, so pairs
    /// that only stand in one statement do not say that. Empty for a text of
    /// several statements.
    public private(set) var together: [[(Side, Side)]] = []

    /// - Parameter names: the tables that a name can stand for.
    public init(in sql: String, among names: TableNames, driver: DriverID) {
        let statements = SQLLexer.lex(sql, driver: driver).statements
        for statement in statements {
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
            var using: [(Side, Side)] = []
            if joined.count == 2, parser.sources.count == 2 {
                using = reader.columnsInUsing.map { (Side(table: joined[0], column: $0), Side(table: joined[1], column: $0)) }
            }
            pairs += using
            if statements.count == 1, statement.transactSQLBoundaries.isEmpty {
                together = (reader.comparisonsOfConditions + [using]).filter { $0.count > 1 }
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

        /// What each ON and each WHERE compares, by the two sources. A condition
        /// belongs to one query, so a name in it is one source throughout.
        var comparisonsOfConditions: [[(Side, Side)]] {
            tokens.indices.filter { ["ON", "WHERE"].contains(keyword(at: $0)) }.flatMap { start -> [[(Side, Side)]] in
                let depth = tokens[start].depth
                let end = (start + 1..<tokens.count).first { tokens[$0].depth < depth || tokens[$0].depth == depth && endsCondition($0) }
                let found = comparisonsThatHold(in: start + 1..<(end ?? tokens.count))
                return Dictionary(grouping: found, by: \.sources).values.map { $0.map(\.pair) }
            }
        }

        /// The comparisons that all have to hold for the condition: those that
        /// AND alone joins, also in parentheses. None of a part with an OR.
        private func comparisonsThatHold(in condition: Range<Int>) -> [(sources: Set<String>, pair: (Side, Side))] {
            var found: [(sources: Set<String>, pair: (Side, Side))] = []
            var open = [condition]
            while let range = open.popLast() {
                guard let depth = range.first.map({ tokens[$0].depth }) else { continue }
                let own = range.filter { tokens[$0].depth == depth }
                guard !own.contains(where: isNoConjunction) else { continue }
                var ends: [Int] = [], isBetween = false
                for index in own {
                    switch keyword(at: index) {
                    case "BETWEEN": isBetween = true
                    case "AND" where isBetween: isBetween = false
                    case "AND": ends.append(index)
                    default: break
                    }
                }
                var start = range.lowerBound
                for end in ends + [range.upperBound] {
                    let part = start..<((start..<end).first { tokens[$0].depth == depth && followsCondition($0) } ?? end)
                    start = end + 1
                    if let last = part.last, isPunctuation("(", at: part.lowerBound), isPunctuation(")", at: last),
                       (part.lowerBound + 1..<last).allSatisfy({ tokens[$0].depth > depth }) {
                        open.append(part.lowerBound + 1..<last)
                    } else if let read = comparison(in: part) {
                        found.append(read)
                    }
                }
            }
            return found
        }

        /// `a.x = b.y` and nothing else.
        private func comparison(in part: Range<Int>) -> (sources: Set<String>, pair: (Side, Side))? {
            let equals = end(ofNameAt: part.lowerBound)
            guard equals < part.upperBound, isPunctuation("=", at: equals), end(ofNameAt: equals + 1) == part.upperBound,
                  let left = side(endingAt: equals - 1), let right = side(startingAt: equals + 1) else { return nil }
            // As they are written, since `c` and `"C"` can be two sources.
            func owner(_ name: Range<Int>) -> String { name.dropLast(2).map { tokens[$0].text(in: source) }.joined() }
            let sources: Set = [owner(part.lowerBound..<equals), owner(equals + 1..<part.upperBound)]
            return sources.count == 2 ? (sources: sources, pair: (left, right)) : nil
        }

        /// Reserved words, behind which nothing of the condition stands, and
        /// SET, which follows the joins of an UPDATE on MySQL
        /// (https://dev.mysql.com/doc/refman/8.4/en/update.html).
        private func endsCondition(_ index: Int) -> Bool {
            switch keyword(at: index) {
            case "ON", "WHERE", "JOIN", "STRAIGHT_JOIN", "GROUP", "ORDER", "HAVING", "UNION", "INTERSECT", "EXCEPT", "SELECT", "SET", "WHEN": true
            default: isPunctuation(",", at: index) || isPunctuation(";", at: index)
            }
        }

        /// Words that can stand behind a condition. Some are functions or names
        /// elsewhere, as in `LEFT(a.x, 2)`, so what follows is still looked at
        /// for an OR.
        private func followsCondition(_ index: Int) -> Bool {
            switch keyword(at: index) {
            case "INNER", "LEFT", "RIGHT", "FULL", "CROSS", "NATURAL", "WINDOW", "LIMIT", "OFFSET", "FETCH", "FOR", "LOCK",
                 "OPTION", "RETURNING": true
            default: false
            }
        }

        /// `||` is an OR on MySQL
        /// (https://dev.mysql.com/doc/refman/8.4/en/logical-operators.html).
        private func isNoConjunction(_ index: Int) -> Bool {
            switch keyword(at: index) {
            case "OR", "XOR", "CASE", "SELECT": true
            default: isPunctuation("|", at: index)
            }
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
            let last = end(ofNameAt: index) - 1
            guard last > index, let column = name(at: last), let owner = name(at: last - 2), let table = tables[owner.lowercased()],
                  isEdge(last + 1, ")") else { return nil }
            return Side(table: table, column: column)
        }

        /// The place behind `schema.table.column`.
        private func end(ofNameAt index: Int) -> Int {
            guard name(at: index) != nil else { return index }
            var end = index + 1
            while isPunctuation(".", at: end), name(at: end + 1) != nil { end += 2 }
            return end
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

        /// Not a column of that name, as in `o.offset`.
        private func keyword(at index: Int) -> String? { isPunctuation(".", at: index - 1) ? nil : word(at: index) }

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
