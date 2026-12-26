import BerryDriverKit
import Foundation

/// The query that finds the rows a statement of MySQL or MariaDB writes or
/// locks. Its plan stands in for that of the statement on a read-only
/// connection, where the servers answer even an EXPLAIN of a write with error
/// 1792 (observed on MySQL 8.4.13 and MariaDB 11.8.10).
///
/// "An update statement is optimized like a SELECT query with the additional
/// overhead of a write"
/// (https://dev.mysql.com/doc/refman/8.4/en/update-optimization.html), but
/// the server can still choose another plan for the write, so whoever shows
/// this one says what it is of.
///
/// The EXPLAIN of the write is not sent on a connection that can write:
/// planning can call a stored function, which can change tables
/// (https://dev.mysql.com/doc/refman/8.4/en/derived-tables.html), and a view
/// hides such a call from the text. The query passes the check for read-only
/// connections, and goes only to one that the server keeps read-only
/// (`PlanSteps.needsReadOnlyConnection`).
public struct ReadOfWrite: Sendable, Equatable {
    public let sql: String
    /// For each parameter in `sql`, its name in the statement.
    private let names: [String]

    /// Nil for a query that locks nothing, for a write that finds no rows by
    /// itself, such as an INSERT of values, for a form that is not known
    /// here, and for a text that servers can read in several ways. Where a
    /// string ends depends on the `sql_mode` when a backslash stands before a
    /// quote, and a WHERE that is taken for a part of the string would be
    /// left out without a trace in the query. Double quotes are read as those
    /// of a string, so this holds for a name under ANSI_QUOTES as well.
    public init?(_ statement: String) {
        guard !ExecutableComment.mayOccur(in: statement) else { return nil }
        let lexed = SQLLexer.lex(statement, driver: .mysql)
        var steps = 0
        guard !SQLStatementClassifier.isAmbiguous(lexed, driver: .mysql, steps: &steps) else { return nil }
        let pieces = lexed.statements.filter { piece in
            piece.tokens.contains { $0.kind != .punctuation(";") }
        }
        guard pieces.count == 1, let parts = WriteText(pieces[0].tokens, in: statement).read() else { return nil }
        let uses = StatementParameters.uses(in: statement, driver: .mysql)
        var texts: [String] = []
        var names: [String] = []
        for part in parts {
            switch part {
            case .added(let text): texts.append(text)
            case .kept(let range):
                texts.append(String(statement.unicodeScalars[range]))
                let kept = uses.filter { $0.range.lowerBound >= range.lowerBound && $0.range.upperBound <= range.upperBound }
                names += kept.map(\.name)
            }
        }
        sql = texts.joined(separator: " ")
        self.names = names
        guard StatementParameters.uses(in: sql, driver: .mysql).count == names.count else { return nil }
    }

    /// The values of `given`, which belong to the statement, for the
    /// parameters of `sql`. A bare `?` has another number there.
    public func binding(from given: [TypedParameter]) -> [TypedParameter] {
        zip(StatementParameters.uses(in: sql, driver: .mysql), names).compactMap { use, name in
            guard var value = given.first(where: { $0.name == name }) else { return nil }
            value.name = use.name
            return value
        }
    }
}

extension QueryService {
    /// The query to plan in place of `statement`, on a read-only connection
    /// to MySQL or MariaDB. Nil where the statement itself is planned.
    /// Throws `PlanRequestRefused.onlyWrites` where neither can be.
    public static func readToPlan(insteadOf statement: String, on session: Session) throws -> ReadOfWrite? {
        guard session.protection.isReadOnly, session.config.driver == .mysql else { return nil }
        if let read = ReadOfWrite(statement) { return read }
        if ReadOnlyMode.asksForPlanOfWrite("EXPLAIN \(statement)") { throw PlanRequestRefused.onlyWrites }
        return nil
    }
}

/// Reads the grammar of
/// https://dev.mysql.com/doc/refman/8.4/en/update.html, delete.html and
/// insert-select.html beside it, and of MariaDB's additions to them.
private struct WriteText {
    enum Part {
        case added(String)
        /// Text of the statement.
        case kept(Range<String.Index>)
    }

    private let tokens: [SQLStatementClassifier.Token]
    private let source: String
    /// The `FOR UPDATE` clauses, each up to the end of its query.
    private var locks: [Range<Int>] = []

    init(_ all: [SQLToken], in source: String) {
        self.source = source
        tokens = all.filter { $0.kind != .punctuation(";") }.map { SQLStatementClassifier.Token($0, in: source) }
        for index in tokens.indices where word(index) == "FOR" && word(index + 1) == "UPDATE" {
            let depth = tokens[index].depth
            let end = tokens[index...].firstIndex { $0.depth < depth } ?? tokens.count
            if locks.last.map({ $0.contains(index) }) != true { locks.append(index..<end) }
        }
    }

    func read() -> [Part]? {
        guard let start = statementStart() else { return nil }
        // INTO after a locking clause names a file or a variable.
        guard !locks.contains(where: { $0.contains { word($0) == "INTO" } }) else { return nil }
        var lead = start
        if word(start) == "WITH" {
            guard let next = first(["SELECT", "UPDATE", "DELETE"], in: start..<tokens.count) else { return nil }
            lead = next
        }
        if word(lead) == "SELECT" { return locks.isEmpty ? nil : kept(start..<tokens.count) }
        // MariaDB's RETURNING is a name on MySQL, and its FOR PORTION OF
        // splits rows.
        guard first(["RETURNING"], in: lead..<tokens.count) == nil,
              !tokens.indices.contains(where: { word($0) == "FOR" && word($0 + 1) == "PORTION" })
        else { return nil }
        let query: [Part]? = switch word(lead) {
        case "UPDATE": update(lead)
        case "DELETE": delete(lead)
        case "INSERT", "REPLACE": lead == start ? insert(lead) : nil
        default: nil
        }
        return query.map { kept(start..<lead) + $0 }
    }

    /// Where the statement begins behind an EXPLAIN that only shows its plan.
    private func statementStart() -> Int? {
        guard let first = word(0), ["EXPLAIN", "DESCRIBE", "DESC"].contains(first) else { return tokens.isEmpty ? nil : 0 }
        let prefix = SQLExplainPrefix(tokens, after: 0, in: source)
        guard let target = prefix.target, !prefix.mayRun, !prefix.setsVariable, !prefix.explainsConnection else { return nil }
        // FOR SCHEMA reads the names in another database.
        return self.first(["FOR"], in: 0..<target) == nil ? target : nil
    }

    // MARK: Statements

    /// Every column, since the server reads whole rows to change them. A
    /// query of some columns could be answered from an index alone.
    private func update(_ lead: Int) -> [Part]? {
        let tables = skipping(["LOW_PRIORITY", "IGNORE"], from: lead + 1)
        guard let set = first(["SET"], in: tables..<tokens.count), set > tables else { return nil }
        let end = first(["WHERE", "ORDER", "LIMIT"], in: (set + 1)..<tokens.count) ?? tokens.count
        guard end > set + 1 else { return nil }
        var columns: [Part] = [.added("*")]
        // Only a subquery among the values has a part in the plan.
        for assignment in list(in: (set + 1)..<end) where assignment.contains(where: { word($0) == "SELECT" }) {
            guard let equals = assignment.first(where: { tokens[$0].kind == .punctuation("=") }),
                  equals + 1 < assignment.upperBound
            else { return nil }
            columns += [.added(",")] + kept((equals + 1)..<assignment.upperBound)
        }
        let rows = kept(tables..<set) + kept(end..<tokens.count)
        return select(lead) + columns + [.added("FROM")] + rows
    }

    private func delete(_ lead: Int) -> [Part]? {
        let start = skipping(["LOW_PRIORITY", "QUICK", "IGNORE"], from: lead + 1)
        guard let from = first(["FROM"], in: start..<tokens.count) else { return nil }
        var targets = start..<from
        var tables = (from + 1)..<tokens.count
        // `DELETE FROM a, b USING a JOIN b`. A delete from one table has no
        // join, so no other USING stands outside of parentheses.
        if targets.isEmpty, let using = first(["USING"], in: tables) {
            targets = tables.lowerBound..<using
            tables = (using + 1)..<tokens.count
        }
        guard !tables.isEmpty else { return nil }
        // MariaDB's `DELETE HISTORY FROM t` deletes old versions of rows.
        if targets.count == 1, word(targets.lowerBound) == "HISTORY", !tables.contains(where: { word($0) == "HISTORY" }) {
            return nil
        }
        let names = list(in: targets).map { target -> String in
            let name = text(target)
            return name.hasSuffix("*") ? name : name + ".*"
        }
        let columns = names.isEmpty ? "*" : names.joined(separator: ", ")
        let rows = names.isEmpty ? oneTable(tables) : kept(tables)
        return select(lead) + [.added(columns), .added("FROM")] + rows
    }

    /// What follows the FROM of a DELETE from one table. There the alias
    /// stands before PARTITION
    /// (https://dev.mysql.com/doc/refman/8.4/en/delete.html), in a SELECT
    /// behind it (https://dev.mysql.com/doc/refman/8.4/en/join.html).
    private func oneTable(_ range: Range<Int>) -> [Part] {
        var alias = range.lowerBound + 1
        while alias + 1 < range.upperBound, tokens[alias].kind == .punctuation(".") { alias += 2 }
        guard let partition = first(["PARTITION"], in: range), partition > alias,
              let close = (partition..<range.upperBound).first(where: { index in
                  tokens[index].depth == 0 && tokens[index].kind == .punctuation(")")
              })
        else { return kept(range) }
        let names = kept(partition..<(close + 1)) + kept(alias..<partition)
        return kept(range.lowerBound..<alias) + names + kept((close + 1)..<range.upperBound)
    }

    /// The query whose rows are inserted.
    private func insert(_ lead: Int) -> [Part]? {
        let rest = (lead + 1)..<tokens.count
        let query = rest.first { index in
            guard tokens[index].depth == 0 else { return false }
            let isOpening = tokens[index].kind == .punctuation("(")
            return ["SELECT", "WITH"].contains(word(isOpening ? index + 1 : index))
        }
        guard let query, first(["VALUES", "SET"], in: rest.lowerBound..<query) == nil else { return nil }
        let end = (query..<tokens.count).first { index in
            tokens[index].depth == 0 && word(index) == "ON" && word(index + 1) == "DUPLICATE" && word(index + 2) == "KEY"
        }
        return kept(query..<(end ?? tokens.count))
    }

    /// SELECT with what stands between the first word and the next, since
    /// optimizer hints are written there
    /// (https://dev.mysql.com/doc/refman/8.4/en/optimizer-hints.html).
    private func select(_ lead: Int) -> [Part] {
        guard lead + 1 < tokens.count else { return [.added("SELECT")] }
        let hints = String(source.unicodeScalars[tokens[lead].range.upperBound..<tokens[lead + 1].range.lowerBound])
        // With its line end, which a comment behind two dashes needs.
        return [.added("SELECT")] + (hints.allSatisfy(\.isWhitespace) ? [] : [.added(hints)])
    }

    // MARK: Tokens

    /// The word at `index`, unless it is a name behind a point, as in
    /// `t.update`.
    private func word(_ index: Int) -> String? {
        guard tokens.indices.contains(index), index == 0 || tokens[index - 1].kind != .punctuation(".") else { return nil }
        return tokens[index].word
    }

    /// The first of `words` outside of parentheses.
    private func first(_ words: Set<String>, in range: Range<Int>) -> Int? {
        range.first { index in
            guard tokens[index].depth == 0, let word = word(index) else { return false }
            return words.contains(word)
        }
    }

    private func skipping(_ words: Set<String>, from start: Int) -> Int {
        var index = start
        while index + 1 < tokens.count, let word = word(index), words.contains(word),
              tokens[index + 1].kind != .punctuation(".") {
            index += 1
        }
        return index
    }

    /// The parts of `range` between commas outside of parentheses.
    private func list(in range: Range<Int>) -> [Range<Int>] {
        var parts: [Range<Int>] = []
        var start = range.lowerBound
        for index in range where tokens[index].depth == 0 && tokens[index].kind == .punctuation(",") {
            parts.append(start..<index)
            start = index + 1
        }
        parts.append(start..<range.upperBound)
        return parts.filter { !$0.isEmpty }
    }

    private func text(_ range: Range<Int>) -> String {
        String(source.unicodeScalars[tokens[range.lowerBound].range.lowerBound..<tokens[range.upperBound - 1].range.upperBound])
    }

    /// The text of these tokens without the locking clauses in it.
    private func kept(_ range: Range<Int>) -> [Part] {
        var parts: [Part] = []
        var start = range.lowerBound
        func add(to end: Int) {
            guard start < end else { return }
            parts.append(.kept(tokens[start].range.lowerBound..<tokens[end - 1].range.upperBound))
        }
        for lock in locks where lock.lowerBound >= start && lock.lowerBound < range.upperBound {
            add(to: lock.lowerBound)
            start = min(lock.upperBound, range.upperBound)
        }
        add(to: range.upperBound)
        return parts
    }
}
