import BerryDriverKit
import Foundation

/// Decides whether an editor's query result maps back to a single table's rows,
/// so the grid can offer in-place editing. Only a plain
/// `SELECT … FROM <table>` that does nothing but read qualifies: a join,
/// grouping, DISTINCT, UNION, function projection or subquery in FROM breaks
/// the 1:1 row→table mapping, and a save can run the statement again.
public enum EditableSelect {
    /// The table when the statement is a simple single-table SELECT of `*` or
    /// bare columns, else nil. An alias (`id AS x`) would make the grid stage
    /// updates against a column that does not exist. The name comes without
    /// its quotes and with the qualifiers it was written with; the caller
    /// matches it against the known objects.
    public static func editableTable(for sql: String, driver: DriverID? = nil) -> String? {
        guard SQLReadProof.isPortablyReadOnly(sql, driver: driver) else { return nil }
        let statements = SQLLexer.lex(sql, driver: driver).statements.filter { !$0.tokens.isEmpty }
        guard statements.count == 1 else { return nil }
        var reader = Reader(tokens: statements[0].tokens, source: sql)
        guard reader.keyword("SELECT"), reader.plainColumns(), let table = reader.tableName() else { return nil }
        reader.alias()
        // PartiQL for DynamoDB has a fixed set of functions, all of which only
        // read, and no user-defined ones
        // (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-functions.html).
        return reader.restOnlyNarrowsRows(allowsCalls: driver == .dynamodb) ? table : nil
    }

    /// Reads the statement's tokens from left to right.
    private struct Reader {
        let tokens: [SQLToken]
        let source: String
        private var position = 0

        init(tokens: [SQLToken], source: String) {
            self.tokens = tokens
            self.source = source
        }

        /// What may follow the table. Anything else, such as GROUP BY, a join
        /// or a lock, makes the rows other than the table's or does more than
        /// read them.
        private static let clauses: Set<String> = ["WHERE", "ORDER", "LIMIT", "OFFSET", "FETCH"]

        /// Words that end those clauses or start one that is refused.
        private static let refusedAfterTable: Set<String> = [
            "GROUP", "HAVING", "WINDOW", "UNION", "EXCEPT", "INTERSECT", "MINUS", "FOR", "INTO",
        ]

        /// Words a parenthesis can follow without calling anything.
        private static let wordsBeforeParenthesis: Set<String> = [
            "WHERE", "AND", "OR", "NOT", "IN", "EXISTS", "ANY", "SOME", "ALL", "BETWEEN", "LIKE", "ILIKE", "IS",
            "CASE", "WHEN", "THEN", "ELSE", "SELECT", "DISTINCT", "FROM", "ON", "USING", "HAVING",
            "UNION", "EXCEPT", "INTERSECT", "LIMIT",
        ]

        /// Words that are the same only after one of these. Elsewhere they can
        /// name a user-defined function, since PostgreSQL does not reserve
        /// them (https://www.postgresql.org/docs/current/sql-keywords-appendix.html).
        private static let wordsBeforeParenthesisAfter: [String: Set<String>] = [
            "BY": ["ORDER", "GROUP", "PARTITION"], "NEXT": ["FETCH"], "FIRST": ["FETCH"],
        ]

        private func word(at index: Int) -> String? {
            guard index < tokens.count, tokens[index].kind == .word else { return nil }
            return tokens[index].text(in: source).uppercased()
        }

        private mutating func punctuation(_ scalar: Unicode.Scalar) -> Bool {
            guard position < tokens.count, tokens[position].kind == .punctuation(scalar) else { return false }
            position += 1
            return true
        }

        mutating func keyword(_ keyword: String) -> Bool {
            guard word(at: position) == keyword else { return false }
            position += 1
            return true
        }

        /// A name, without its quotes.
        private mutating func name() -> String? {
            guard position < tokens.count else { return nil }
            let text = tokens[position].text(in: source)
            switch tokens[position].kind {
            case .word:
                position += 1
                return text
            case .quotedIdentifier:
                position += 1
                guard let close = text.last else { return nil }
                return text.dropFirst().dropLast().replacingOccurrences(of: "\(close)\(close)", with: "\(close)")
            default:
                return nil
            }
        }

        /// Reads `*` or a list of columns up to and including FROM.
        mutating func plainColumns() -> Bool {
            repeat {
                guard column() else { return false }
            } while punctuation(",")
            return keyword("FROM")
        }

        private mutating func column() -> Bool {
            repeat {
                if punctuation("*") { return true }
                guard word(at: position) != "FROM", name() != nil else { return false }
            } while punctuation(".")
            return true
        }

        /// SQL Server lets the schema between two dots be left out.
        mutating func tableName() -> String? {
            guard var table = name() else { return nil }
            while punctuation(".") {
                table += "."
                if position < tokens.count, tokens[position].kind == .punctuation(".") { continue }
                guard let part = name() else { return nil }
                table += part
            }
            return table
        }

        mutating func alias() {
            if keyword("AS") {
                _ = name()
                return
            }
            if let word = word(at: position), Self.clauses.contains(word) || Self.refusedAfterTable.contains(word) {
                return
            }
            _ = name()
        }

        /// Whether the rest filters, orders and limits the table's rows and
        /// calls no function. One in the text could write, and only a few
        /// built-in ones are known by name.
        func restOnlyNarrowsRows(allowsCalls: Bool) -> Bool {
            guard position < tokens.count, tokens[position].kind != .punctuation(";") else {
                return position >= tokens.count - 1
            }
            guard let clause = word(at: position), Self.clauses.contains(clause) else { return false }
            for index in position..<tokens.count {
                if tokens[index].depth == 0, let word = word(at: index), Self.refusedAfterTable.contains(word) {
                    return false
                }
                if !allowsCalls, tokens[index].kind == .punctuation("("), isCall(openedAt: index) { return false }
            }
            return true
        }

        private func isCall(openedAt index: Int) -> Bool {
            if index > 1, tokens[index - 2].kind == .punctuation(".") { return true }
            switch tokens[index - 1].kind {
            case .word:
                let name = word(at: index - 1) ?? ""
                if let before = Self.wordsBeforeParenthesisAfter[name] {
                    return index < 2 || !before.contains(word(at: index - 2) ?? "")
                }
                return !Self.wordsBeforeParenthesis.contains(name)
            case .quotedIdentifier:
                return true
            default:
                return false
            }
        }
    }
}
