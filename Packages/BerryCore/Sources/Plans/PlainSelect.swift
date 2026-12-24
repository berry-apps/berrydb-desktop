import BerryDriverKit

/// A SELECT that is nothing but tables, comparisons and an order.
///
/// `EXPLAIN QUERY PLAN` says how a table is read, not how much of it. How
/// much follows only for a statement in which nothing can end a read early,
/// so this takes in a small language and gives up on everything else: LIMIT,
/// DISTINCT, GROUP BY, set operations, functions, EXISTS and views are not
/// among what it reads.
struct PlainSelect {
    struct Source {
        var table: String
        /// The name in the plan, in lower case.
        var planName: String
    }

    struct Column: Hashable {
        /// Both in lower case.
        var qualifier: String?
        var name: String
    }

    /// `column operator value`. The value is another column, or a number, a
    /// string or a parameter.
    struct Comparison {
        var column: Column
        var other: Column?
        var isEquality = false
        /// `<>`, which no index answers.
        var isInequality = false
        /// Whether the column is compared with a bare number.
        var hasNumber = false
        /// The source whose LEFT JOIN it belongs to.
        var optionalSource: Int?

        var columns: [Column] { [column] + (other.map { [$0] } ?? []) }
    }

    var sources: [Source] = []
    /// Of WHERE and ON together, all of which a row has to meet.
    var conditions: [Comparison] = []
    /// A subquery in the list of columns that adds up or counts rows.
    var total: [PlainSelect] = []

    init?(_ statement: String, driver: DriverID) {
        guard let parser = PlainSelectParser(statement, driver: driver), let select = parser.whole() else { return nil }
        self = select
    }

    fileprivate init() {}
}

extension PlainSelect {
    /// What the statement compares with a constant by an operator that an
    /// index answers, where a row has to meet all of it, what an index helps
    /// most first. Any SELECT with one WHERE of its own is read, whatever else
    /// it has.
    static func conditionsForAnIndex(of statement: String, driver: DriverID) -> [Comparison] {
        guard let parser = PlainSelectParser(statement, driver: driver) else { return [] }
        let conditions = parser.conditionsOfWhere().filter { $0.other == nil && !$0.isInequality }
        // For a range SQLite can prefer to read the table in the order that is
        // asked for.
        let ranges = conditions.filter { !$0.isEquality && parser.givesOrder(by: $0.column) }
        return conditions.filter(\.isEquality) + ranges
    }

    /// Whether every table is known and nothing in the conditions could turn
    /// out to be constant, after which SQLite reads nothing at all.
    func isCertain(in tables: [String: PlanSchema.Table], around outer: [Source] = []) -> Bool {
        let visible = sources + outer
        guard Set(visible.map(\.planName)).count == visible.count else { return false }
        func owners(of column: Column) -> [String] {
            visible.filter { source in
                (column.qualifier ?? source.planName) == source.planName
                    && tables[source.table.lowercased()]?.columns.contains(column.name) == true
            }.map(\.planName)
        }
        // A name that is no column can be a word from the list of columns,
        // as in `SELECT 5 AS n FROM t WHERE n = 6`, or a string in double
        // quotes. Both are constants.
        guard conditions.allSatisfy({ $0.columns.allSatisfy { owners(of: $0).count == 1 } }) else { return false }
        func resolved(_ column: Column) -> Column {
            Column(qualifier: owners(of: column).first, name: column.name)
        }
        let inside = Set(sources.map(\.planName))
        for condition in conditions {
            let columns = condition.columns.map(resolved)
            guard Set(columns).count == columns.count else { return false }
            // Without a column of the tables here it is settled before they
            // are read.
            guard columns.contains(where: { inside.contains($0.qualifier ?? "") }) else { return false }
            if let source = condition.optionalSource,
               !columns.contains(where: { $0.qualifier == sources[source].planName }) { return false }
        }
        // SQLite puts the value of `x = 5` in place of other uses of `x`,
        // which makes a constant of `x = 6`.
        let uses = conditions.flatMap { $0.columns.map(resolved) }
        for condition in conditions where condition.isEquality && condition.other == nil {
            let column = resolved(condition.column)
            guard uses.count(where: { $0 == column }) == 1 else { return false }
        }
        return total.allSatisfy { !$0.conditions.isEmpty && $0.isCertain(in: tables, around: visible) }
    }
}

private struct PlainSelectParser {
    private let tokens: [SQLToken]
    private let source: String
    private var position = 0

    /// Nil unless `statement` is one SELECT, with or without the words that
    /// ask for its plan.
    init?(_ statement: String, driver: DriverID) {
        let statements = SQLLexer.lex(statement, driver: driver).statements.map(\.tokens).filter { !$0.isEmpty }
        guard statements.count == 1, var tokens = statements.first else { return nil }
        if tokens.last?.kind == .punctuation(";") { tokens.removeLast() }
        self.tokens = tokens
        source = statement
        for word in ["EXPLAIN", "QUERY", "PLAN"] { _ = take(word) }
        guard word() == "SELECT" else { return nil }
    }

    // MARK: Tokens

    private func kind(_ offset: Int = 0) -> SQLToken.Kind? {
        tokens.indices.contains(position + offset) ? tokens[position + offset].kind : nil
    }

    private func word(_ offset: Int = 0) -> String? {
        guard kind(offset) == .word else { return nil }
        return tokens[position + offset].text(in: source).uppercased()
    }

    private mutating func take(_ expected: String) -> Bool {
        guard word() == expected else { return false }
        position += 1
        return true
    }

    private mutating func takeMark(_ expected: Unicode.Scalar) -> Bool {
        guard kind() == .punctuation(expected) else { return false }
        position += 1
        return true
    }

    /// Whether the token follows the one before it without a space, as the
    /// two characters of `<=` do.
    private var isAttached: Bool {
        position > 0 && position < tokens.count && tokens[position - 1].range.upperBound == tokens[position].range.lowerBound
    }

    /// Words that are never a name here.
    private static let reserved: Set<String> = [
        "ALL", "AND", "AS", "ASC", "BETWEEN", "CASE", "CAST", "COLLATE", "CROSS", "CURRENT_DATE", "CURRENT_TIME",
        "CURRENT_TIMESTAMP", "DESC", "DISTINCT", "ELSE", "END", "ESCAPE", "EXCEPT", "EXISTS", "FALSE", "FILTER", "FROM",
        "FULL", "GLOB", "GROUP", "HAVING", "IN", "INDEXED", "INNER", "INTERSECT", "IS", "ISNULL", "JOIN", "LEFT", "LIKE",
        "LIMIT", "MATCH", "NATURAL", "NOT", "NOTNULL", "NULL", "NULLS", "OFFSET", "ON", "OR", "ORDER", "OUTER", "OVER",
        "RAISE", "REGEXP", "RIGHT", "SELECT", "SET", "TABLE", "THEN", "TRUE", "UNION", "USING", "VALUES", "WHEN", "WHERE",
        "WINDOW", "WITH",
    ]

    private mutating func name() -> String? {
        switch kind() {
        case .word:
            let text = tokens[position].text(in: source)
            guard let first = text.unicodeScalars.first, !":@$#".unicodeScalars.contains(first),
                  !Self.reserved.contains(text.uppercased()) else { return nil }
            position += 1
            return text
        case .quotedIdentifier:
            position += 1
            return SQLStatementClassifier.unquoted(tokens[position - 1].text(in: source))
        default: return nil
        }
    }

    // MARK: Statement

    func whole() -> PlainSelect? {
        var parser = self
        guard let select = parser.select(isTotal: false), parser.position == parser.tokens.count else { return nil }
        return select
    }

    private mutating func select(isTotal: Bool) -> PlainSelect? {
        guard take("SELECT") else { return nil }
        var select = PlainSelect()
        if isTotal {
            guard total() else { return nil }
        } else {
            guard let totals = list() else { return nil }
            select.total = totals
        }
        guard take("FROM"), readSources(into: &select) else { return nil }
        if take("WHERE") {
            guard let conditions = conditions() else { return nil }
            select.conditions += conditions
        }
        if !isTotal, take("ORDER") {
            guard take("BY"), order() else { return nil }
        }
        return select
    }

    /// `count(*)` or `sum(x)`: a function that needs every row.
    private mutating func total() -> Bool {
        guard let function = word(), ["COUNT", "SUM", "TOTAL", "AVG"].contains(function) else { return false }
        position += 1
        guard takeMark("(") else { return false }
        if !takeMark("*") { guard column() != nil else { return false } }
        return takeMark(")")
    }

    /// Goes through the list of columns up to FROM. Nil when a function or
    /// DISTINCT is in it.
    private mutating func list() -> [PlainSelect]? {
        var totals: [PlainSelect] = []
        var startsItem = true
        while let kind = kind(), word() != "FROM" {
            if kind == .punctuation("(") {
                guard startsItem, word(1) == "SELECT" else { return nil }
                position += 1
                guard let subquery = select(isTotal: true), takeMark(")") else { return nil }
                totals.append(subquery)
                // Within an expression it could be left out for some rows.
                if take("AS") { guard name() != nil else { return nil } } else { _ = name() }
                guard word() == "FROM" || self.kind() == .punctuation(",") else { return nil }
                continue
            }
            if kind == .punctuation(")") || word() == "DISTINCT" { return nil }
            startsItem = kind == .punctuation(",")
            position += 1
        }
        return totals
    }

    private mutating func readSources(into select: inout PlainSelect) -> Bool {
        var isOptional = false
        while true {
            guard let table = name(), kind() != .punctuation("("), kind() != .punctuation(".") else { return false }
            let alias: String?
            if take("AS") {
                alias = name()
                guard alias != nil else { return false }
            } else {
                alias = name()
            }
            select.sources.append(.init(table: table, planName: (alias ?? table).lowercased()))
            if take("ON") {
                guard let conditions = conditions() else { return false }
                let source = isOptional ? select.sources.count - 1 : nil
                select.conditions += conditions.map { condition in
                    var condition = condition
                    condition.optionalSource = source
                    return condition
                }
            } else if isOptional {
                return false
            }
            isOptional = false
            if takeMark(",") || take("JOIN") { continue }
            if take("LEFT") {
                _ = take("OUTER")
                isOptional = true
            } else if !take("INNER"), !take("CROSS") {
                return true
            }
            guard take("JOIN") else { return false }
        }
    }

    private mutating func order() -> Bool {
        repeat {
            if kind() == .number { position += 1 } else { guard column() != nil else { return false } }
            if take("COLLATE") { guard name() != nil else { return false } }
            if !take("ASC") { _ = take("DESC") }
            if take("NULLS") { guard take("FIRST") || take("LAST") else { return false } }
        } while takeMark(",")
        return true
    }

    // MARK: Conditions

    private mutating func column() -> PlainSelect.Column? {
        guard let first = name()?.lowercased() else { return nil }
        guard takeMark(".") else { return .init(qualifier: nil, name: first) }
        return name().map { .init(qualifier: first, name: $0.lowercased()) }
    }

    /// A number, a string or a parameter. NULL is none: SQLite can settle a
    /// comparison with it beforehand.
    private mutating func constant() -> Bool {
        let start = position
        if takeMark("?") {
            if isAttached, kind() == .number { position += 1 }
            return true
        }
        if !takeMark("-") { _ = takeMark("+") }
        switch kind() {
        case .number:
            position += 1
            // The lexer gives `1.5` in three tokens.
            while isAttached, kind() == .number || kind() == .punctuation(".") { position += 1 }
            return true
        case .string where position == start:
            position += 1
            return true
        case .word where position == start:
            guard let first = tokens[position].text(in: source).unicodeScalars.first,
                  ":@$".unicodeScalars.contains(first) else { break }
            position += 1
            return true
        default: break
        }
        position = start
        return false
    }

    /// `=`, `==`, `<`, `<=`, `>`, `>=`, `<>` or `!=`.
    private mutating func comparisonOperator() -> String? {
        var text = ""
        while case .punctuation(let scalar) = kind(), "=<>!".unicodeScalars.contains(scalar), text.isEmpty || isAttached {
            text.unicodeScalars.append(scalar)
            position += 1
        }
        return ["=", "==", "<", "<=", ">", ">=", "<>", "!="].contains(text) ? text : nil
    }

    private mutating func comparison() -> PlainSelect.Comparison? {
        let start = position
        guard var comparison = comparisonOfAColumn() else { return nil }
        comparison.hasNumber = tokens[start..<position].contains { $0.kind == .number }
        return comparison
    }

    private mutating func comparisonOfAColumn() -> PlainSelect.Comparison? {
        if let column = column() {
            if take("BETWEEN") {
                guard constant(), take("AND"), constant() else { return nil }
                return .init(column: column)
            }
            if take("IN") {
                guard takeMark("("), constant() else { return nil }
                var count = 1
                while takeMark(",") {
                    guard constant() else { return nil }
                    count += 1
                }
                return takeMark(")") ? .init(column: column, isEquality: count == 1) : nil
            }
            guard let sign = comparisonOperator() else { return nil }
            var comparison = PlainSelect.Comparison(
                column: column, isEquality: ["=", "=="].contains(sign), isInequality: ["<>", "!="].contains(sign)
            )
            if constant() { return comparison }
            comparison.other = self.column()
            return comparison.other == nil ? nil : comparison
        }
        guard constant(), let sign = comparisonOperator(), let column = column() else { return nil }
        return .init(column: column, isEquality: ["=", "=="].contains(sign), isInequality: ["<>", "!="].contains(sign))
    }

    /// Whether a condition can end here. `x = 5 + 1` and `x = 5 OR y` go on.
    private var isAtEndOfCondition: Bool {
        switch kind() {
        case nil, .punctuation(")"), .punctuation(","): true
        case .word:
            ["AND", "WHERE", "GROUP", "ORDER", "LIMIT", "HAVING", "WINDOW", "JOIN", "LEFT", "INNER", "CROSS"].contains(word() ?? "")
        default: false
        }
    }

    private mutating func conditions() -> [PlainSelect.Comparison]? {
        var conditions: [PlainSelect.Comparison] = []
        repeat {
            guard let comparison = comparison(), isAtEndOfCondition else { return nil }
            conditions.append(comparison)
        } while take("AND")
        return conditions
    }

    /// Whether no order or groups are asked for, or first of all by `column`.
    func givesOrder(by column: PlainSelect.Column) -> Bool {
        var parser = self
        for position in tokens.indices where tokens[position].depth == 0 && tokens[position].kind == .word {
            parser.position = position
            // Duplicates are found by an order as well.
            if parser.take("DISTINCT") { return false }
            if parser.take("GROUP") || parser.take("ORDER") {
                guard parser.take("BY"), let first = parser.column(), first.name == column.name else { return false }
                // Without a qualifier there is only one column of that name.
                let isSameTable = first.qualifier == nil || column.qualifier == nil || first.qualifier == column.qualifier
                return isSameTable && !renamesAColumn(to: column.name)
            }
        }
        return true
    }

    /// Whether the list of columns gives something `name`, as in
    /// `SELECT y AS x`. ORDER BY x then means that.
    private func renamesAColumn(to name: String) -> Bool {
        var parser = self
        for position in tokens.indices.dropFirst() {
            parser.position = position
            if parser.word() == "FROM", tokens[position].depth == 0 { return false }
            guard parser.name()?.lowercased() == name else { continue }
            switch tokens[position - 1].kind {
            case .number, .string, .quotedIdentifier, .punctuation(")"): return true
            case .word:
                let before = tokens[position - 1].text(in: source).uppercased()
                if before == "AS" || before == "END" || !Self.reserved.contains(before) { return true }
            default: break
            }
        }
        return false
    }

    /// Whether a condition names a column and holds no AND, where one side
    /// could be constant. With `AND FALSE` nothing is read, whatever index
    /// there is.
    private func dependsOnRows(_ condition: Range<Int>) -> Bool {
        var parser = self, namesColumn = false
        for position in condition {
            parser.position = position
            if parser.word() == "AND" { return false }
            if parser.name() != nil, parser.kind() != .punctuation("(") { namesColumn = true }
        }
        return namesColumn
    }

    /// The comparisons of the WHERE among other conditions; none when only
    /// one of several has to be met.
    func conditionsOfWhere() -> [PlainSelect.Comparison] {
        let words = tokens.map { $0.kind == .word ? $0.text(in: source).uppercased() : "" }
        // Another SELECT could be the one that reads the table.
        guard words.count(where: { $0 == "SELECT" }) == 1, !words.contains(where: ["INDEXED", "RIGHT", "FULL"].contains),
              let start = tokens.indices.first(where: { tokens[$0].depth == 0 && words[$0] == "WHERE" }) else { return [] }
        let ends: Set = ["GROUP", "ORDER", "LIMIT", "HAVING", "WINDOW"]
        let end = tokens.indices[(start + 1)...].first { tokens[$0].depth == 0 && ends.contains(words[$0]) } ?? tokens.count
        // CASE holds conditions of its own without parentheses.
        guard !(start..<end).contains(where: { tokens[$0].depth == 0 && ["OR", "CASE"].contains(words[$0]) }) else { return [] }

        var found: [PlainSelect.Comparison] = []
        var parser = self
        parser.position = start + 1
        while parser.position < end {
            let condition = parser.position
            if let comparison = parser.comparison(), parser.isAtEndOfCondition {
                found.append(comparison)
                parser.position += 1
                continue
            }
            let next = tokens.indices[condition..<end].first { tokens[$0].depth == 0 && words[$0] == "AND" } ?? end
            guard parser.dependsOnRows(condition..<next) else { return [] }
            // Its AND belongs to it and starts no condition.
            if words[condition..<next].contains("BETWEEN") { return [] }
            parser.position = next + 1
        }
        return found
    }
}
