import BerryDriverKit
import Foundation

/// The places of a statement that are filled in when it runs, such as `:id`,
/// and the statement as each engine takes the values: apart from the text.
public enum StatementParameters {
    /// One place, named as it is written.
    public struct Use: Sendable, Equatable {
        /// A bare `?` has its number in the statement added: `?1`, `?2`.
        public let name: String
        public let range: Range<String.Index>
        /// Written `?`, so another place than every other one.
        public let isBare: Bool
        /// Of a bare `?`, the code between it and the one before it in the
        /// statement, in the form that a new layout does not change.
        public var code = ""
        /// What a bare `?` is compared with or written to, such as `city =`.
        /// Nil where only its place in a list tells.
        public var subject: String?
    }

    /// Why a statement with parameters is not run.
    public enum Refusal: Error, Sendable, Equatable {
        /// The engine takes no values apart from the text.
        case engine
        /// The engine takes none for a statement that starts with this word.
        case statement(lead: String)
        /// It fills a temporary table, which SQL Server drops as the call
        /// that carries the values ends.
        case temporaryTable
        /// It starts with a command that only `sqlcmd` runs, such as `:r`.
        case clientCommand(String)
    }

    /// The parameters of one statement, in the order they are written. `:name` on
    /// every SQL engine, and what the engine itself reads as one, where it
    /// cannot be anything else: `$1` on PostgreSQL, where `?` is an operator
    /// (https://www.postgresql.org/docs/current/functions-json.html), `?` on
    /// MySQL and DynamoDB, and `?`, `?1`, `@name` and `$name` on SQLite. On
    /// MySQL and SQL Server `@name` is a variable. Literals, comments and the
    /// definition of a routine have none, and the `$1` of a PostgreSQL
    /// `PREPARE` gets its value from each `EXECUTE`
    /// (https://www.postgresql.org/docs/current/sql-prepare.html). That of an
    /// `EXPLAIN (GENERIC_PLAN)` does need one: the server takes it without a
    /// value only in the simple query protocol (`transformExplainStmt` in
    /// https://github.com/postgres/postgres/blob/REL_16_STABLE/src/backend/parser/analyze.c),
    /// and the driver sends every statement in the extended one.
    public static func uses(in statement: String, driver: DriverID?) -> [Use] {
        guard let driver, isSQL(driver), statement.utf8.contains(where: { ":?$@".utf8.contains($0) }) else { return [] }
        let pieces = SQLLexer.lex(statement, driver: driver).statements
        // Its body goes on behind each `;`.
        if let first = pieces.first, definesRoutine(first.tokens, in: statement) { return [] }
        var bare = 0
        return pieces.flatMap { piece in
            let found = uses(among: piece.tokens, in: statement, driver: driver, bare: &bare)
            guard driver == .postgres, piece.tokens.first?.text(in: statement).uppercased() == "PREPARE" else { return found }
            return found.filter { !$0.name.hasPrefix("$") }
        }
    }

    /// Whether the statements of the engine are SQL. Those of DynamoDB are
    /// PartiQL.
    package static func isSQL(_ driver: DriverID) -> Bool {
        [.postgres, .mysql, .sqlite, .libsql, .sqlserver, .dynamodb].contains(driver)
    }

    /// Whether the statement creates or changes a routine, a trigger or an
    /// event, whose body is not run now.
    static func definesRoutine(_ tokens: [SQLToken], in text: String) -> Bool {
        definesRoutine(tokens.lazy.filter { $0.kind == .word && $0.depth == 0 }.map { $0.text(in: text).uppercased() })
    }

    /// - Parameter words: the words of the statement outside parentheses, in
    ///   upper case.
    static func definesRoutine(_ words: some Collection<String>) -> Bool {
        guard let lead = words.first, lead == "CREATE" || lead == "ALTER" else { return false }
        for word in words.dropFirst().prefix(12) {
            if ["FUNCTION", "PROCEDURE", "PROC", "TRIGGER", "EVENT", "PACKAGE"].contains(word) { return true }
            if ["TABLE", "VIEW", "INDEX", "AS", "USER", "ROLE", "SCHEMA", "DATABASE"].contains(word) { return false }
        }
        return false
    }

    private static func uses(among tokens: [SQLToken], in text: String, driver: DriverID, bare: inout Int) -> [Use] {
        let isSQLite = driver == .sqlite || driver == .libsql
        var uses: [Use] = []
        // On PostgreSQL, for each open `[` whether it is the subscript of an
        // array, where a colon stands between two bounds
        // (https://www.postgresql.org/docs/current/arrays.html#ARRAYS-ACCESSING).
        var brackets: [Bool] = []
        var afterBare = 0
        for (index, token) in tokens.enumerated() {
            let previous = index > 0 ? tokens[index - 1] : nil
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            func touches(_ other: SQLToken?) -> Bool { other?.range.lowerBound == token.range.upperBound }
            func add(_ name: String, to end: SQLToken) {
                uses.append(Use(name: name, range: token.range.lowerBound..<end.range.upperBound, isBare: false))
            }
            // `::type`, `label:` and the `:30` of a time follow something
            // directly; a value never does.
            let followsOperand = previous.map { $0.range.upperBound == token.range.lowerBound && isOperand($0) } ?? false
            switch token.kind {
            case .word where isSQLite && !followsOperand:
                let name = token.text(in: text)
                if let first = name.first, ":@$".contains(first), name.count > 1 { add(name, to: token) }
            case .punctuation("["):
                let opensArray = previous?.kind == .word && previous?.text(in: text).uppercased() == "ARRAY"
                let isNested = brackets.last == false && !(previous.map(isOperand) ?? false)
                brackets.append(!opensArray && !isNested)
            case .punctuation("("):
                brackets.append(false)
            case .punctuation("]"), .punctuation(")"):
                _ = brackets.popLast()
            case .punctuation(":") where !isSQLite && !followsOperand:
                guard let next, touches(next), next.kind == .word, driver != .postgres || brackets.last != true else { continue }
                add(":" + next.text(in: text), to: next)
            case .punctuation("$") where driver == .postgres && !followsOperand:
                guard let next, touches(next), next.kind == .number else { continue }
                add("$" + next.text(in: text), to: next)
            case .punctuation("?") where isSQLite || driver == .mysql || driver == .dynamodb:
                if isSQLite, let next, touches(next), next.kind == .number {
                    let number = next.text(in: text)
                    add("?" + number, to: next)
                    // The next bare one is counted from the highest number
                    // (https://www.sqlite.org/lang_expr.html#parameters).
                    bare = max(bare, Int(number) ?? 0)
                } else {
                    bare += 1
                    uses.append(Use(
                        name: "?\(bare)", range: token.range, isBare: true,
                        code: code(of: tokens[afterBare..<index], in: text), subject: subject(before: index, of: tokens, in: text)
                    ))
                    afterBare = index + 1
                }
            default: break
            }
        }
        return uses
    }

    /// The tokens as written, but for the case of a keyword.
    private static func code(of tokens: ArraySlice<SQLToken>, in text: String) -> String {
        let written = tokens.map { token -> String in
            let own = token.text(in: text)
            guard token.kind == .word else { return own }
            let upper = own.uppercased()
            return SQLFormatterWords.keywords.contains(upper) ? upper : own
        }
        return written.joined(separator: " ")
    }

    private static let comparingWords: Set<String> = ["NOT", "LIKE", "GLOB", "REGEXP", "RLIKE", "MATCH", "BETWEEN", "IS"]

    /// Reads a name, a comparison and the `?` at `place`, from its end. Any
    /// other form, such as `a + b = ?`, has no subject.
    private static func subject(before place: Int, of tokens: [SQLToken], in text: String) -> String? {
        func upperWord(_ index: Int) -> String? {
            guard index >= 0, tokens[index].kind == .word else { return nil }
            return tokens[index].text(in: text).uppercased()
        }
        func isName(_ index: Int) -> Bool {
            guard index >= 0 else { return false }
            if tokens[index].kind == .quotedIdentifier { return true }
            guard let spelled = upperWord(index) else { return false }
            return !SQLFormatterWords.keywords.contains(spelled)
        }
        func compares(_ index: Int) -> Bool {
            if case .punctuation(let scalar) = tokens[index].kind { return "=<>!".unicodeScalars.contains(scalar) }
            guard let spelled = upperWord(index) else { return false }
            return comparingWords.contains(spelled)
        }
        if let count = upperWord(place - 1), count == "LIMIT" || count == "OFFSET" { return count }
        var first = place
        // The upper bound of `BETWEEN ? AND ?`.
        if upperWord(place - 1) == "AND", upperWord(place - 3) == "BETWEEN", tokens[place - 2].kind == .punctuation("?") {
            first = place - 2
        }
        let end = first
        while first > 0, compares(first - 1) { first -= 1 }
        guard first < end, isName(first - 1) else { return nil }
        let comparison = first
        first -= 1
        while first > 1, tokens[first - 1].kind == .punctuation("."), isName(first - 2) { first -= 2 }
        if first > 0 {
            switch tokens[first - 1].kind {
            case .word, .punctuation("("), .punctuation(","): break
            default: return nil
            }
        }
        let name = tokens[first..<comparison].map { $0.text(in: text) }.joined()
        let parts = tokens[comparison..<place].map { $0.text(in: text).uppercased() }
        let separator = tokens[comparison].kind == .word ? " " : ""
        return name + " " + parts.joined(separator: separator)
    }

    private static func isOperand(_ token: SQLToken) -> Bool {
        switch token.kind {
        case .word, .number, .quotedIdentifier, .string, .dollarBody: true
        case .punctuation(let scalar): scalar == ":" || scalar == ")" || scalar == "]"
        case .executableComment: false
        }
    }

    // MARK: - What can take values

    /// Nil for a statement without parameters, or one that takes them.
    public static func refusal(of statement: String, driver: DriverID) -> Refusal? {
        guard !uses(in: statement, driver: driver).isEmpty else { return nil }
        guard let taking = leads[driver] else { return .engine }
        let parts = SQLLexer.lex(statement, driver: driver).statements.map(\.tokens)
        let lead = parts.first?.first { $0.kind == .word }?.text(in: statement).uppercased() ?? ""
        if driver == .sqlserver, parts.first?.first?.kind == .punctuation(":"), clientCommands.contains(lead) {
            return .clientCommand(":" + lead.lowercased())
        }
        guard taking.contains(lead) else { return .statement(lead: lead) }
        // Statements that share a variable are sent as one text.
        if driver == .sqlserver, parts.contains(where: { makesTemporaryTable($0, in: statement) }) { return .temporaryTable }
        return nil
    }

    private static let common: Set<String> = ["SELECT", "WITH", "VALUES", "INSERT", "UPDATE", "DELETE", "EXPLAIN"]

    /// PostgreSQL gives the values to a statement it plans and to CALL
    /// (https://www.postgresql.org/docs/current/sql-prepare.html); MySQL
    /// prepares more, of which these can hold a value
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-prepared-statements.html).
    /// On SQL Server a `SET` or a `USE` would end with the call that carries
    /// the values.
    private static let leads: [DriverID: Set<String>] = [
        .postgres: common.union(["MERGE", "CALL", "TABLE"]),
        .mysql: common.union(["REPLACE", "CALL", "DO", "SET", "TABLE"]),
        .sqlite: common.union(["REPLACE"]),
        .libsql: common.union(["REPLACE"]),
        .sqlserver: common.subtracting(["EXPLAIN"]).union(["MERGE", "EXEC", "EXECUTE", "DECLARE", "IF", "WHILE", "PRINT"]),
    ]

    /// https://learn.microsoft.com/en-us/sql/tools/sqlcmd/sqlcmd-commands
    private static let clientCommands: Set<String> = [
        "CONNECT", "ED", "ERROR", "EXIT", "HELP", "LIST", "LISTVAR", "ON", "OUT", "PERFTRACE", "QUIT", "R", "RESET",
        "SERVERLIST", "SETVAR", "XML",
    ]

    /// Whether a `CREATE TABLE` or a `SELECT … INTO` makes a `#table`. One
    /// with two `#` stays until the session ends
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-table-transact-sql#temporary-tables),
    /// and the `INTO` of an `OUTPUT` names a table that is there.
    private static func makesTemporaryTable(_ tokens: [SQLToken], in text: String) -> Bool {
        let words = tokens.map { $0.text(in: text).uppercased() }
        var verb = ""
        for (index, word) in words.enumerated() where tokens[index].kind == .word && tokens[index].depth == 0 {
            switch word {
            case "SELECT", "INSERT", "MERGE", "OUTPUT", "CREATE":
                verb = word
            case "INTO" where verb == "SELECT", "TABLE" where verb == "CREATE":
                // The last part of a name such as `tempdb..#t`.
                var last = index + 1
                while last < words.count, words[last] == "." || (last + 1 < words.count && words[last + 1] == ".") { last += 1 }
                guard last < words.count else { return false }
                let name = words[last].drop { $0 == "[" || $0 == "\"" }
                if name.hasPrefix("#"), !name.hasPrefix("##") { return true }
            default:
                break
            }
        }
        return false
    }

    // MARK: - The statement as it is sent

    /// A statement with the placeholders of its engine.
    struct Bound: Sendable, Equatable {
        let sql: String
        /// One for each placeholder, in the order the driver takes them.
        let values: [TypedParameter]
        /// Where each parameter was written and what stands there now, in
        /// bytes of UTF-8.
        fileprivate let edits: [(written: Range<Int>, sent: Range<Int>)]
        fileprivate let source: String

        static func == (a: Bound, b: Bound) -> Bool { a.sql == b.sql && a.values == b.values }
    }

    /// `statement` with a placeholder in place of each parameter, and the
    /// values from `given` that belong to them. Throws a `Refusal`, or
    /// `ParameterMissing` for one that `given` does not have.
    static func bind(_ statement: String, to given: [TypedParameter], driver: DriverID) throws -> Bound {
        if let reason = refusal(of: statement, driver: driver) { throw reason }
        let values = Dictionary(given.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var numbers: [String: Int] = [:]
        var sent: [TypedParameter] = []
        var sql = ""
        var edits: [(written: Range<Int>, sent: Range<Int>)] = []
        var end = statement.startIndex
        let taken = driver == .sqlserver ? variables(in: statement) : []
        let tokens = driver == .postgres ? SQLLexer.lex(statement, driver: driver).statements.flatMap(\.tokens) : []
        var next = 0
        for use in uses(in: statement, driver: driver) {
            while next < tokens.count, tokens[next].range.lowerBound < use.range.upperBound { next += 1 }
            guard let value = values[use.name] else { throw ParameterMissing(name: use.name) }
            var key = use.name
            // PostgreSQL gives a parameter the type of the first place that
            // has one, and refuses it when an earlier place had none
            // (`check_parameter_resolution_walker` in
            // https://github.com/postgres/postgres/blob/master/src/backend/parser/parse_param.c).
            // `$1 IS NULL OR city = $1` is such a case, so the question for
            // NULL is a parameter of its own there.
            let hasNoType = value.type == .text && isAskedForNull(before: next, among: tokens, in: statement)
            if hasNoType { key += " IS NULL" }
            // MySQL counts its placeholders, so there each place is one.
            let number = driver == .mysql ? sent.count + 1 : numbers[key] ?? sent.count + 1
            if number > sent.count {
                sent.append(value)
                sent[number - 1].name = driver == .sqlserver
                    ? variable(for: use.name, number: number, besides: taken.union(sent.dropLast().map { $0.name.lowercased() }))
                    : (driver == .postgres ? "$" : "?") + String(number)
                sent[number - 1].value = stored(value, driver: driver)
                numbers[key] = number
            }
            sql += statement[end..<use.range.lowerBound]
            let place = placeholder(for: sent[number - 1], number: number, driver: driver) + (hasNoType ? "::text" : "")
            let start = sql.utf8.count
            sql += place
            let written = statement.utf8.distance(from: statement.startIndex, to: use.range.lowerBound)
            edits.append((
                written..<(written + statement.utf8.distance(from: use.range.lowerBound, to: use.range.upperBound)),
                start..<sql.utf8.count
            ))
            end = use.range.upperBound
        }
        sql += statement[end...]
        return Bound(sql: sql, values: sent, edits: edits, source: statement)
    }

    /// Whether the parameter of PostgreSQL that ends before the token `next`
    /// is asked for NULL: `:x IS NULL`, `(:x) IS NOT NULL` or `:x ISNULL`.
    private static func isAskedForNull(before next: Int, among tokens: [SQLToken], in statement: String) -> Bool {
        // The parameter has two tokens, the `:` or `$` and what follows it.
        var opening = next - 3
        var last = next
        while opening >= 0, last < tokens.count,
              tokens[opening].kind == .punctuation("("), tokens[last].kind == .punctuation(")") {
            opening -= 1
            last += 1
        }
        let words = tokens.dropFirst(last).prefix(3).map { $0.text(in: statement).uppercased() }
        let isOneWord = words.first == "ISNULL" || words.first == "NOTNULL"
        guard isOneWord || words.starts(with: ["IS", "NULL"]) || words == ["IS", "NOT", "NULL"] else { return false }
        guard opening >= 0 else { return true }
        // The function has a type for it in `f(:x) IS NULL`, and the column
        // in `a = :x IS NULL`, where the comparison comes before IS
        // (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-PRECEDENCE).
        switch tokens[opening].kind {
        case .word: return last == next || beforeCondition.contains(tokens[opening].text(in: statement).uppercased())
        case .punctuation(let scalar): return scalar == "(" || scalar == ","
        default: return false
        }
    }

    private static let beforeCondition: Set<String> = ["WHERE", "AND", "OR", "NOT", "ON", "WHEN", "HAVING", "SELECT"]

    /// A type is written only where the value alone would be read as another
    /// one: `$1 + interval '1 day'` takes an untyped value for an interval,
    /// and MySQL compares a decimal sent as text as a double. A text stays
    /// untyped on PostgreSQL, like a literal in quotes, so that it can be
    /// compared with a column of any type. A whole number has the type of
    /// the same number written in the statement
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-CONSTANTS-NUMERIC).
    private static func placeholder(for value: TypedParameter, number: Int, driver: DriverID) -> String {
        switch driver {
        case .postgres:
            switch value.type {
            case .date: "$\(number)::date"
            case .timestamp: "$\(number)::" + (hasOffset(value.value) ? "timestamptz" : "timestamp")
            case .integer: "$\(number)::" + (isLong(value.value) ? "bigint" : "integer")
            case .decimal: "$\(number)::numeric"
            case .boolean: "$\(number)::boolean"
            case .text: "$\(number)"
            }
        case .mysql:
            if value.type == .decimal, case .text(let text) = value.value {
                "CAST(? AS DECIMAL(65, \(min(text.split(separator: ".").dropFirst().first?.count ?? 0, 30))))"
            } else {
                "?"
            }
        case .sqlserver: value.name
        default: "?\(number)"
        }
    }

    private static func isLong(_ value: SQLParameter) -> Bool {
        guard case .int(let number) = value else { return false }
        return Int32(exactly: number) == nil
    }

    private static func hasOffset(_ value: SQLParameter) -> Bool {
        guard case .text(let text) = value, let time = text.firstIndex(of: ":") else { return false }
        return text[time...].contains { "Zz+-".contains($0) }
    }

    /// SQLite has no decimal numbers, and sorts every number before every
    /// text (https://www.sqlite.org/datatype3.html), so a decimal sent as
    /// text would be more than any number.
    private static func stored(_ value: TypedParameter, driver: DriverID) -> SQLParameter {
        guard driver == .sqlite || driver == .libsql, value.type == .decimal, case .text(let text) = value.value,
              let number = Double(text)
        else { return value.value }
        return .double(number)
    }

    private static func variables(in statement: String) -> Set<String> {
        Set(SQLLexer.lex(statement, driver: .sqlserver).statements.flatMap(\.tokens)
            .filter { $0.kind == .word }.map { $0.text(in: statement).lowercased() }.filter { $0.hasPrefix("@") })
    }

    /// `:id` as `@id`, which is what an error of the server then names. SQL
    /// Server can take `@id` and `@ID` for the same.
    private static func variable(for name: String, number: Int, besides taken: Set<String>) -> String {
        let plain = "@" + name.drop { !($0.isLetter || $0 == "_") }
        return taken.contains(plain.lowercased()) ? "\(plain)_\(number)_value" : plain
    }
}

/// A parameter that nobody gave a value.
struct ParameterMissing: LocalizedError, Equatable {
    let name: String
    var errorDescription: String? { "The parameter \(name) has no value." }
}

extension StatementParameters.Refusal: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .engine: "This database takes no values apart from the statement."
        case .statement(let lead): "\(lead) takes no values apart from the statement."
        case .temporaryTable: "SQL Server drops the temporary table as soon as a statement with values ends."
        case .clientCommand(let command): "\(command) is a command of sqlcmd, not SQL."
        }
    }
}

extension StatementParameters {
    /// Hands the bound statement to `send`, for a connection that is not the
    /// session's own.
    static func stream(
        _ statement: String, binding given: [TypedParameter], driver: DriverID,
        through send: (String, [TypedParameter]) -> AsyncThrowingStream<ResultEvent, Error>
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        guard !given.isEmpty else { return send(statement, []) }
        let bound: Bound
        do { bound = try bind(statement, to: given, driver: driver) } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        let events = send(bound.sql, bound.values)
        return AsyncThrowingStream { continuation in
            let reading = Task {
                do {
                    for try await event in events { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: (error as? DriverError).map(bound.translated) ?? error)
                }
            }
            continuation.onTermination = { _ in reading.cancel() }
        }
    }

    /// Sends a statement with `given` on `connection`, one that is not the
    /// session's own. Values are refused where it takes none.
    static func runner(
        on connection: any DriverConnection, binding given: [TypedParameter], driver: DriverID
    ) -> QueryService.StatementRunner {
        { sql in
            stream(sql, binding: given, driver: driver) { text, values in
                guard !values.isEmpty else { return connection.execute(text) }
                guard let binding = connection as? any ParameterBinding else {
                    return AsyncThrowingStream { $0.finish(throwing: Refusal.engine) }
                }
                return binding.execute(text, binding: values, in: nil)
            }
        }
    }

    /// `message` of a server without `values`, which it can quote.
    package static func masked(_ message: String, values: [TypedParameter]) -> String {
        values.compactMap { value -> String? in
            switch value.value {
            case .null, .bool: nil
            case .int(let number): String(number)
            case .double(let number): String(number)
            case .text(let text): text.isEmpty ? nil : text
            }
        }
        // A value that is part of another one would leave the rest of it.
        .sorted { $0.count > $1.count }
        .reduce(message) { masking($1, in: $0) }
    }

    /// Servers write a value in quotes, in brackets or bare, and cut a long
    /// one, so its start counts as well.
    private static func masking(_ value: String, in message: String) -> String {
        let start = value.prefix(24)
        var masked = ""
        var rest = message[...]
        while let found = rest.range(of: start) {
            let length = zip(rest[found.lowerBound...], value).prefix { $0 == $1 }.count
            let end = rest.index(found.lowerBound, offsetBy: length)
            let before = rest[..<found.lowerBound].last ?? masked.last
            let isPart = [before, rest[end...].first].contains { $0?.isLetter == true || $0?.isNumber == true }
            masked += rest[..<found.lowerBound]
            masked += isPart && length < 24 ? String(rest[found.lowerBound..<end]) : SQLSecretRedactor.mask
            rest = rest[end...]
        }
        return masked + rest
    }
}

extension StatementParameters.Bound {
    func translated(_ error: DriverError) -> DriverError {
        guard case .queryFailed(let message, let code, var fields?) = error, let place = fields.place else { return error }
        fields.place = self.place(place)
        return .queryFailed(message: message, code: code, fields: fields)
    }

    /// `message` of the server without the values.
    func masked(_ message: String) -> String { StatementParameters.masked(message, values: values) }

    /// `place`, which the server counted in the text it was sent, in the text
    /// as written.
    func place(_ place: ErrorPlace) -> ErrorPlace {
        switch place {
        case .utf8(let offset):
            guard (0...sql.utf8.count).contains(offset) else { return place }
            return .utf8(written(offset))
        case .scalar(let number):
            let scalars = sql.unicodeScalars
            guard number > 0, let index = scalars.index(scalars.startIndex, offsetBy: number - 1, limitedBy: scalars.endIndex)
            else { return place }
            let offset = written(sql.utf8.distance(from: sql.startIndex, to: index))
            let end = source.utf8.index(source.startIndex, offsetBy: offset, limitedBy: source.endIndex) ?? source.endIndex
            return .scalar(source.unicodeScalars.distance(from: source.startIndex, to: end) + 1)
        case .rest(let rest, _):
            // MySQL quotes the text from the wrong word on.
            guard !rest.isEmpty, sql.hasSuffix(rest) else { return place }
            return .utf8(written(sql.utf8.count - rest.utf8.count))
        case .name, .word:
            return place
        }
    }

    private func written(_ offset: Int) -> Int {
        var shift = 0
        for edit in edits {
            guard offset >= edit.sent.lowerBound else { break }
            if offset < edit.sent.upperBound { return edit.written.lowerBound }
            shift = edit.written.upperBound - edit.sent.upperBound
        }
        return offset + shift
    }
}
