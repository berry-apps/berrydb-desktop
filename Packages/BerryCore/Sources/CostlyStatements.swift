import BerryDriverKit
import Foundation

/// A statement as the server counted it: all runs that differ only in their
/// values. It is kept in memory only.
public struct CostlyStatement: Sendable, Equatable, Identifiable {
    /// The place in the list it was read with.
    public let id: Int
    /// The server's own name for it.
    package let key: String
    /// The text without values, for all to see and to copy.
    public let text: String
    /// The text the server can plan. It may hold values.
    let source: String?
    let isSourceCut: Bool
    public let database: String?
    public let login: String?
    public let runs: Double
    /// In seconds.
    public let total: Double
    public let average: Double
    public let rows: Double?
    /// Whether it is of a kind that BerryDB sends in the background, whoever
    /// sent it (`ListedStatementText.isSystem`).
    public let isSystem: Bool
}

/// The statements that the server counted only together, for want of room to
/// keep them apart. They have no text, so there is nothing to open, to plan or
/// to copy.
public struct StatementRemainder: Sendable, Equatable {
    public let runs: Double
    /// In seconds.
    public let total: Double
    public let rows: Double?
}

/// One reading of the server's record.
public struct StatementListing: Sendable, Equatable {
    public let statements: [CostlyStatement]
    /// How many the server has in all.
    public let available: Int
    /// Since when they were counted, by the server's clock. Nil where it does
    /// not say.
    public let since: Date?
    /// Whether the server takes no new runs into the record.
    public let isPaused: Bool
    /// Whether that is for want of room.
    public let isFull: Bool
    /// The privilege without which the statements of others are left out.
    public let missingPrivilege: String?
    public let login: String?
    public let request: StatementRequest
    public let readAt: Date
    /// Nil where the server kept all statements apart.
    public var remainder: StatementRemainder?
}

public enum StatementReading: Sendable, Equatable {
    case listing(StatementListing)
    /// There is nothing to read, or it may not be read.
    case missing(StatementSourceMissing)
}

public struct StatementSourceMissing: Sendable, Equatable {
    public let state: StatementSourceState
    public let database: String
    public let privilege: String?
    public let login: String?
    public let version: String?
}

/// Why a listed statement has no plan to show.
public enum StatementPlanRefused: Error, Sendable, Equatable {
    /// It has placeholders, and the server plans none without their values.
    case lacksValues
    /// The server kept only the beginning of its text.
    case cutOff
    /// It is of a kind that has no plan.
    case noPlan
    /// The server no longer has one for it.
    case notKept
    /// It is too large or not built as BerryDB knows it, so nothing tells the
    /// values of whoever sent the statement from names.
    case notUnderstood
}

/// Reads what a server recorded about its statements, on the monitor
/// connection, so that it waits for nothing the user runs. It turns nothing
/// on, and no text it reads reaches the history.
public struct CostlyStatementReader: Sendable {
    private let connections: MetadataConnections
    private let router: PlanRouter

    /// `connections` is a pool opened for `SideConnectionPurpose.monitor`.
    public init(connections: MetadataConnections, router: PlanRouter) {
        self.connections = connections
        self.router = router
    }

    /// The first `limit` statements of the whole record in the given order.
    public func read(
        order: StatementOrder = .total, isAscending: Bool = false, limit: Int = 100, on session: Session
    ) async throws -> StatementReading {
        guard let statistics = session.dialect.statementStatistics else {
            throw DriverError.unsupported("This connection has no record of its statements")
        }
        var request = StatementRequest(database: Self.database(of: session))
        (request.order, request.isAscending, request.limit) = (order, isAscending, limit)
        return try await reading(on: session) { [request] querying in
            try await Self.read(statistics, request: request, driver: session.config.driver, from: querying)
        }
    }

    private static func database(of session: Session) -> String {
        session.requiredDatabase ?? (session.connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase
            ?? session.config.database ?? ""
    }

    /// Gives up as the list of sessions does, whose bounds it takes.
    private func reading<Value: Sendable>(
        on session: Session, _ body: @escaping @Sendable (any ActivityQuerying) async throws -> Value
    ) async throws -> Value {
        let bound = ServerActivityMonitor.listBound, connections = connections
        let connection = try await connections.connection(for: session, within: bound)
        let answer: Value? = try await boundedResult(within: bound) {
            do {
                return try await body(MonitorQuerying(session: session, connection: connection))
            } catch {
                // The next read connects again.
                if await !connection.ping() { await connections.discard(connection, sessionID: session.id) }
                throw error
            }
        }
        guard let answer else {
            await connections.abandon(connection, sessionID: session.id)
            throw ServerActivityMonitor.noAnswer(within: bound)
        }
        return answer
    }

    static func read(
        _ statistics: StatementStatisticsSQL, request: StatementRequest, driver: DriverID, from querying: any ActivityQuerying
    ) async throws -> StatementReading {
        var request = request
        var state = StatementSourceState.recording
        var login: String?, privilege: String?, isFull = false
        func missing(_ state: StatementSourceState, _ privilege: String?) -> StatementReading {
            .missing(StatementSourceMissing(
                state: state, database: request.database, privilege: privilege, login: login, version: request.version
            ))
        }
        do {
            for check in statistics.checks(request.database) where state == .recording {
                guard let answer = try await querying.rows(check).records.first else { continue }
                state = answer.text("state").flatMap(StatementSourceState.init) ?? .recording
                login = answer.text("login") ?? login
                privilege = answer.text("view_needs") ?? privilege
                if answer.number("is_full") == 1 { isFull = true }
                request.schema = answer.text("schema_name") ?? request.schema
                request.version = answer.text("version") ?? request.version
            }
            guard state == .recording || state == .paused else { return missing(state, privilege) }
            var unknown: (any Error)?
            for list in statistics.lists(request) {
                do {
                    let records = Self.sorted(try await querying.rows(list).records, by: request)
                    return .listing(StatementListing(
                        statements: records.enumerated().compactMap { statement($1, at: $0, driver: driver) },
                        available: records.first?.number("entries").flatMap { Int(wholePartOf: $0) } ?? 0,
                        since: records.first?.number("since").map { Date(timeIntervalSince1970: $0) },
                        isPaused: state == .paused, isFull: isFull, missingPrivilege: privilege, login: login, request: request,
                        readAt: Date(), remainder: records.first.flatMap(remainder)
                    ))
                } catch DriverError.queryFailed(let message, let code?, let fields) where statistics.unknown.contains(code) {
                    unknown = DriverError.queryFailed(message: message, code: code, fields: fields)
                }
            }
            throw unknown ?? DriverError.unsupported("No statement reads the record of this server")
        } catch DriverError.queryFailed(_, let code?, _) where statistics.refusals.contains(code) {
            return missing(.needsPrivilege, statistics.privilege)
        } catch DriverError.queryFailed(_, let code?, _) where statistics.unknown.contains(code) {
            return missing(.needsNewerServer, nil)
        }
    }

    /// MySQL goes on counting while it sorts, so what it sends can be a little
    /// out of order. Rows that are alike keep the order they came in.
    private static func sorted(_ records: [ActivityRecord], by request: StatementRequest) -> [ActivityRecord] {
        let column = request.order.rawValue
        let placed = records.enumerated().map { (place: $0, cost: $1.number(column) ?? -1, record: $1) }
        return placed.sorted { one, other in
            if one.cost == other.cost { return one.place < other.place }
            return request.isAscending ? one.cost < other.cost : one.cost > other.cost
        }.map(\.record)
    }

    private static func remainder(_ row: ActivityRecord) -> StatementRemainder? {
        guard let runs = row.number("rest_runs"), runs > 0 else { return nil }
        return StatementRemainder(runs: runs, total: row.number("rest_seconds") ?? 0, rows: row.number("rest_rows"))
    }

    private static func statement(_ row: ActivityRecord, at place: Int, driver: DriverID) -> CostlyStatement? {
        guard let key = row.text("id"), let listed = row.text("statement") else { return nil }
        let sample = row.text("sample")
        let text = ListedStatementText.withoutValues(listed, driver: driver, quotesAreNames: row.number("quotes_are_names") != 0)
        return CostlyStatement(
            id: place, key: key, text: text, source: sample ?? (driver == .postgres ? listed : text),
            isSourceCut: row.number("is_sample_cut") == 1, database: row.text("db"), login: row.text("login"),
            runs: row.number("runs") ?? 0, total: row.number("seconds") ?? 0, average: row.number("average") ?? 0,
            rows: row.number("row_total"), isSystem: ListedStatementText.isSystem(text, driver: driver)
        )
    }

    // MARK: Plans

    /// The plan the server expects for `statement`, or the one it kept, with a
    /// `?` for each value. The statement does not run. Throws
    /// `StatementPlanRefused` where there is nothing to show, and
    /// `SidePlanRefused` for one that the server could only plan on a
    /// connection that can write.
    public func plan(of statement: CostlyStatement, in listing: StatementListing, on session: Session) async throws -> RawPlan {
        guard let statistics = session.dialect.statementStatistics else { throw StatementPlanRefused.noPlan }
        let driver = session.config.driver
        if case .stored(let format, let query) = statistics.plan {
            guard let sql = query(statement.key, listing.request.database) else { throw StatementPlanRefused.notKept }
            let answer = try await reading(on: session) { try await $0.rows(sql) }
            guard let plan = answer.rows.first?.first?.displayString, !plan.isEmpty else { throw StatementPlanRefused.notKept }
            return try Self.withoutValues(RawPlan(
                format: format, columns: answer.columns.map { ColumnMeta(name: $0, declaredType: "") }, rows: [[.text(plan)]]
            ))
        }
        guard let source = statement.source, Self.canHavePlan(source, driver: driver) else {
            throw StatementPlanRefused.noPlan
        }
        guard !statement.isSourceCut else { throw StatementPlanRefused.cutOff }
        let lacksValues = ListedStatementText.hasPlaceholders(source, driver: driver)
        if lacksValues {
            // PostgreSQL has a setting for plans without values from 12 on
            // (https://www.postgresql.org/docs/12/release-12.html).
            let version = driver == .postgres ? await router.serverVersion(of: session) : nil
            guard let major = version.flatMap({ Int($0.prefix { $0.isNumber }) }), major >= 12 else {
                throw StatementPlanRefused.lacksValues
            }
        }
        let steps = try QueryService.planSteps(for: source, detail: .structured, lacksValues: lacksValues, on: session)
        let database = statement.database ?? listing.request.database
        return try Self.withoutValues(try await router.capture(steps, inDatabase: database, on: session))
    }

    static func withoutValues(_ plan: RawPlan) throws -> RawPlan {
        guard let masked = PlanValueMask.mask(plan) else { throw StatementPlanRefused.notUnderstood }
        return masked
    }

    /// EXPLAIN also takes statements such as CREATE TABLE … AS, whose text
    /// alone does not say whether the server plans it.
    private static func canHavePlan(_ text: String, driver: DriverID) -> Bool {
        guard SQLExplain.opensPlannedStatement(text, driver: driver),
              let tokens = SQLLexer.lex(text, driver: driver).statements.first?.tokens,
              let lead = tokens.first(where: { $0.kind != .punctuation("(") })
        else { return false }
        return ServerActivityMonitor.plannedLeads.contains(lead.text(in: text).uppercased())
    }
}

/// The text of a statement as a server lists it.
enum ListedStatementText {
    /// `text` with a `?` for each value that is still in it. MySQL puts
    /// placeholders in itself. PostgreSQL does so too, but keeps statements
    /// such as CREATE ROLE as they were sent, and any other one whose entry it
    /// dropped while it ran
    /// (https://www.postgresql.org/docs/current/pgstatstatements.html), and
    /// nothing in the text says so. SQL Server keeps each text as it was sent.
    /// `quotesAreNames` says what `"a"` is, where the lexer takes it for a
    /// name.
    static func withoutValues(_ text: String, driver: DriverID, quotesAreNames: Bool = true) -> String {
        let read = SQLLexer.lex(text, driver: driver)
        let tokens = read.statements.flatMap(\.tokens)
        var index = 0, start = text.startIndex
        if driver == .sqlserver, let end = declarationEnd(tokens, in: text) {
            index = end + 1
            start = tokens[end].range.upperBound
        }
        let clean = masked(
            text, tokens, from: index, after: start, quotesAreNames: quotesAreNames, hasNumbers: driver != .mysql,
            reference: driver == .postgres ? "$" : nil, isDigest: driver == .mysql,
            words: driver == .postgres ? settingWords(tokens, in: text) : []
        )
        return SQLSecretRedactor.redact(clean.trimmingCharacters(in: .whitespacesAndNewlines), driver: driver)
    }

    /// The words that PostgreSQL takes for texts in `SET name = word, word`,
    /// also behind ALTER ROLE and the like
    /// (https://www.postgresql.org/docs/current/sql-set.html).
    private static func settingWords(_ tokens: [SQLToken], in text: String) -> Set<Int> {
        func word(_ index: Int) -> String {
            tokens[index].kind == .word ? tokens[index].text(in: text).uppercased() : ""
        }
        func isName(_ index: Int) -> Bool { tokens[index].kind == .word || tokens[index].kind == .quotedIdentifier }
        guard !tokens.isEmpty, ["SET", "ALTER", "CREATE"].contains(word(0)) else { return [] }
        var found: Set<Int> = []
        for start in tokens.indices where word(start) == "SET" {
            var index = start + 1
            while index < tokens.count, word(index) != "TO", isName(index) || tokens[index].kind == .punctuation(".") { index += 1 }
            guard index < tokens.count, word(index) == "TO" || tokens[index].kind == .punctuation("=") else { continue }
            repeat {
                if index + 1 < tokens.count, isName(index + 1) { found.insert(index + 1) }
                index += 2
            } while index < tokens.count && tokens[index].kind == .punctuation(",")
        }
        return found
    }

    /// `text`, a condition or a statement in the plan of a server, with a `?`
    /// for each value. All of it becomes one `?` where a text in it does not
    /// end or a word or a number stands right beside it: it may have a quote in
    /// it that the server did not write twice, and with two of them every text
    /// ends, as in `'Students' Union, Teachers' College'`.
    static func planTextWithoutValues(_ text: String, driver: DriverID) -> String {
        // MySQL numbers the parts of a query as in `(select #2)`, which its
        // own statements have for a comment. Only a backslash makes a text of
        // MySQL end elsewhere than one of PostgreSQL.
        let isNumbered = driver == .mysql && !text.contains("\\")
        let read = SQLLexer.lex(text, driver: isNumbered ? .postgres : driver)
        let tokens = read.statements.flatMap(\.tokens)
        let isInDoubt = tokens.indices.contains { index in
            guard isJoined(index, in: tokens) else { return false }
            let last = tokens[index - 1], next = tokens[index].kind
            if last.kind == .string { return [.word, .number, .string].contains(next) }
            guard next == .string else { return false }
            return last.kind == .number || last.kind == .word && !isTextPrefix(last.text(in: text))
        }
        guard !isInDoubt, !read.hazards.contains(.unterminated) else { return "?" }
        var reference: Unicode.Scalar?
        if driver == .postgres { reference = "$" } else if isNumbered { reference = "#" }
        return masked(
            text, tokens, from: 0, after: text.startIndex, quotesAreNames: driver == .postgres, hasNumbers: true,
            reference: reference, isDigest: false
        )
    }

    /// Whether `word` can stand right before a text: a character set of MySQL
    /// such as `_utf8mb4`, a letter as in `N'…'`, or a type as in `DATE'…'`.
    private static func isTextPrefix(_ word: String) -> Bool {
        word.hasPrefix("_") || ["B", "N", "X", "DATE", "TIME", "TIMESTAMP", "INTERVAL"].contains(word.uppercased())
    }

    /// `text` from `start` on, where the token at `first` is the next one. A
    /// number behind `reference` is no value, and the tokens at `words` are
    /// some. `isDigest` is for MySQL, which puts a space on both sides of every
    /// token.
    private static func masked(
        _ text: String, _ tokens: [SQLToken], from first: Int, after start: String.Index, quotesAreNames: Bool, hasNumbers: Bool,
        reference: Unicode.Scalar?, isDigest: Bool, words: Set<Int> = []
    ) -> String {
        var clean = "", index = first, start = start
        while index < tokens.count {
            let token = tokens[index]
            let isText = !quotesAreNames && token.kind == .quotedIdentifier && text.unicodeScalars[token.range.lowerBound] == "\""
            var end: Int?
            if isText || words.contains(index) {
                end = index
            } else if !isReference(index, in: tokens, of: text, reference) {
                end = endOfValue(at: index, in: tokens, of: text, hasNumbers: hasNumbers)
            }
            if !isDigest || !isTight(token, after: clean, in: text) { clean += gap(start..<token.range.lowerBound, in: text) }
            clean += end == nil ? token.text(in: text) : "?"
            let last = end ?? index
            start = tokens[last].range.upperBound
            index = last + 1
        }
        return clean + gap(start..<text.endIndex, in: text)
    }

    /// Whether the token at `index` is the `1` of `$1`, or of `(InitPlan 1)`,
    /// by which a plan of PostgreSQL names another step.
    private static func isReference(
        _ index: Int, in tokens: [SQLToken], of text: String, _ reference: Unicode.Scalar?
    ) -> Bool {
        guard let reference, index > 0 else { return false }
        let last = tokens[index - 1]
        if reference == "$", last.kind == .word { return ["InitPlan", "SubPlan"].contains(last.text(in: text)) }
        return last.kind == .punctuation(reference) && isJoined(index, in: tokens)
    }

    /// What stands between two tokens, without comments: any word in one can be
    /// a value, such as the name of a customer.
    private static func gap(_ range: Range<String.Index>, in text: String) -> String {
        let gap = text.unicodeScalars[range]
        guard !gap.allSatisfy(\.properties.isWhitespace) else { return String(gap) }
        return gap.contains("\n") ? "\n" : " "
    }

    /// The last token of the value that begins at `index`. Nil where none does.
    private static func endOfValue(at index: Int, in tokens: [SQLToken], of text: String, hasNumbers: Bool) -> Int? {
        switch tokens[index].kind {
        case .string, .dollarBody: return index
        case .word:
            // The letter of `N'…'`, `B'…'` and `X'…'` is a token of its own.
            guard isJoined(index + 1, in: tokens), tokens[index + 1].kind == .string else { return nil }
            return ["N", "B", "X"].contains(tokens[index].text(in: text).uppercased()) ? index + 1 : nil
        case .number where hasNumbers: return endOfNumber(at: index, in: tokens, of: text)
        case .punctuation(".") where hasNumbers:
            // `.5`
            guard isJoined(index + 1, in: tokens), tokens[index + 1].kind == .number else { return nil }
            return endOfNumber(at: index + 1, in: tokens, of: text)
        default: return nil
        }
    }

    /// The lexer reads the digits of a number as one token, and `0x1F`, `1.5`
    /// and `1.5e-3` as several that stand side by side.
    private static func endOfNumber(at index: Int, in tokens: [SQLToken], of text: String) -> Int {
        var last = index
        while isJoined(last + 1, in: tokens) {
            let next = tokens[last + 1], before = tokens[last].text(in: text)
            let goesOn: Bool
            switch next.kind {
            case .number, .punctuation("."): goesOn = true
            case .punctuation("-"), .punctuation("+"): goesOn = before == "e" || before == "E"
            case .word: goesOn = continuesNumber(next.text(in: text), after: before)
            default: goesOn = false
            }
            guard goesOn else { return last }
            last += 1
        }
        return last
    }

    /// `x1F` behind a zero, `e5`, `e` before a sign, and the `_000` that
    /// PostgreSQL reads from 16 on. Not the `AND` of `a=1AND b=2`, which SQL
    /// Server accepts.
    private static func continuesNumber(_ word: String, after before: String) -> Bool {
        let letters = word.lowercased().unicodeScalars
        if letters.first == "x" { return before == "0" }
        guard letters.first == "e" || letters.first == "_" else { return false }
        guard let second = letters.dropFirst().first else { return true }
        return isDigit(second)
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0"..."9").contains(scalar) }

    private static func isJoined(_ index: Int, in tokens: [SQLToken]) -> Bool {
        index > 0 && index < tokens.count && tokens[index].range.lowerBound == tokens[index - 1].range.upperBound
    }

    /// Whether a digest of MySQL reads better, and as one name or call, when
    /// the space before `token` goes. `COUNT ( * )` is an error to the server
    /// (https://dev.mysql.com/doc/refman/8.4/en/function-resolution.html).
    private static func isTight(_ token: SQLToken, after clean: String, in text: String) -> Bool {
        if clean.hasSuffix(".") || clean.hasSuffix("(") { return true }
        switch token.kind {
        case .punctuation("."), .punctuation(","), .punctuation(")"), .punctuation(";"): return true
        case .punctuation("("):
            let word = clean.reversed().prefix { $0.isLetter || $0.isNumber || $0 == "_" }
            return MySQLFunctions.names.contains(String(word.reversed()).uppercased())
        default: return false
        }
    }

    /// SQL Server puts `(@1 int,@2 varchar(8000))` before a text with
    /// parameters. The position of its last parenthesis.
    private static func declarationEnd(_ tokens: [SQLToken], in text: String) -> Int? {
        guard tokens.first?.kind == .punctuation("("), tokens.count > 1, tokens[1].text(in: text).hasPrefix("@") else { return nil }
        return tokens.indices.first { $0 > 0 && tokens[$0].kind == .punctuation(")") && tokens[$0].depth == 0 }
    }

    static func hasPlaceholders(_ text: String, driver: DriverID) -> Bool {
        if driver == .postgres { return PlanReader.parameter(in: text) != nil }
        return SQLLexer.lex(text, driver: driver).statements.contains { statement in
            statement.tokens.contains { $0.kind == .punctuation("?") }
        }
    }
}

/// Built-in functions that MySQL takes for a name when a space comes before
/// their parenthesis (`sql/lex.h`, SQL functions, in
/// https://github.com/mysql/mysql-server/blob/8.4/sql/lex.h).
private enum MySQLFunctions {
    static let names: Set<String> = [
        "ADDDATE", "BIT_AND", "BIT_OR", "BIT_XOR", "CAST", "COUNT", "CURDATE", "CURTIME", "DATE_ADD", "DATE_SUB", "EXTRACT",
        "GROUP_CONCAT", "JSON_ARRAYAGG", "JSON_OBJECTAGG", "MAX", "MID", "MIN", "NOW", "POSITION", "SESSION_USER", "STD", "STDDEV",
        "STDDEV_POP", "STDDEV_SAMP", "SUBDATE", "SUBSTR", "SUBSTRING", "SUM", "SYSDATE", "SYSTEM_USER", "TRIM", "VARIANCE",
        "VAR_POP", "VAR_SAMP",
    ]
}
