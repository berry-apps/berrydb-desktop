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
    /// Whether it only reads the server's own tables, changes a setting of its
    /// session or asks for a plan, as BerryDB does in the background.
    public let isSystem: Bool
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
    /// The privilege without which the statements of others are left out.
    public let missingPrivilege: String?
    public let login: String?
    public let request: StatementRequest
    public let readAt: Date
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

/// Why a listed statement has no plan to show. The server was not asked.
public enum StatementPlanRefused: Error, Sendable, Equatable {
    /// It has placeholders, and the server plans none without their values.
    case lacksValues
    /// The server kept only the beginning of its text.
    case cutOff
    /// It is of a kind that has no plan.
    case noPlan
    /// The server no longer has one for it.
    case notKept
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
        var login: String?, privilege: String?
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
                request.schema = answer.text("schema_name") ?? request.schema
                request.version = answer.text("version") ?? request.version
            }
            guard state == .recording || state == .paused else { return missing(state, privilege) }
            var unknown: (any Error)?
            for list in statistics.lists(request) {
                do {
                    let records = try await querying.rows(list).records
                    return .listing(StatementListing(
                        statements: records.enumerated().compactMap { statement($1, at: $0, driver: driver) },
                        available: records.first?.number("entries").map { Int($0) } ?? 0,
                        since: records.first?.number("since").map { Date(timeIntervalSince1970: $0) },
                        isPaused: state == .paused, missingPrivilege: privilege, login: login, request: request, readAt: Date()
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

    private static func statement(_ row: ActivityRecord, at place: Int, driver: DriverID) -> CostlyStatement? {
        guard let key = row.text("id"), let listed = row.text("statement") else { return nil }
        let sample = row.text("sample")
        let text = ListedStatementText.withoutValues(listed, driver: driver)
        return CostlyStatement(
            id: place, key: key, text: text, source: sample ?? (driver == .postgres ? listed : text),
            isSourceCut: row.number("is_sample_cut") == 1, database: row.text("db"), login: row.text("login"),
            runs: row.number("runs") ?? 0, total: row.number("seconds") ?? 0, average: row.number("average") ?? 0,
            rows: row.number("row_total"), isSystem: ListedStatementText.isSystem(text, driver: driver)
        )
    }

    // MARK: Plans

    /// The plan the server expects for `statement`, or the one it kept. The
    /// statement does not run. Throws `StatementPlanRefused` where the server
    /// would be asked in vain, and `SidePlanRefused` for one that it could
    /// only plan on a connection that can write.
    public func plan(of statement: CostlyStatement, in listing: StatementListing, on session: Session) async throws -> RawPlan {
        guard let statistics = session.dialect.statementStatistics else { throw StatementPlanRefused.noPlan }
        let driver = session.config.driver
        if case .stored(let format, let query) = statistics.plan {
            guard let sql = query(statement.key, listing.request.database) else { throw StatementPlanRefused.notKept }
            let answer = try await reading(on: session) { try await $0.rows(sql) }
            guard let plan = answer.rows.first?.first?.displayString, !plan.isEmpty else { throw StatementPlanRefused.notKept }
            return RawPlan(
                format: format, columns: answer.columns.map { ColumnMeta(name: $0, declaredType: "") }, rows: [[.text(plan)]]
            )
        }
        guard let source = statement.source, SQLExplain.opensPlannedStatement(source, driver: driver) else {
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
        return try await router.capture(steps, inDatabase: statement.database ?? listing.request.database, on: session)
    }
}

/// The text of a statement as a server lists it.
enum ListedStatementText {
    /// `text` with a `?` for each value that is still in it. PostgreSQL and
    /// MySQL put placeholders in themselves, except that PostgreSQL keeps
    /// statements such as CREATE ROLE as they were sent. SQL Server keeps each
    /// text as it was sent.
    static func withoutValues(_ text: String, driver: DriverID) -> String {
        let read = SQLLexer.lex(text, driver: driver)
        var tokens = read.statements.flatMap(\.tokens)[...]
        var start = text.startIndex
        if driver == .sqlserver, let end = declarationEnd(tokens, in: text) {
            start = tokens[end].range.upperBound
            tokens = tokens[(end + 1)...]
        }
        var clean = ""
        for token in tokens {
            let isValue = switch token.kind {
            case .string, .dollarBody: true
            case .number: driver == .sqlserver
            default: false
            }
            let gap = text.unicodeScalars[start..<token.range.lowerBound]
            // MySQL puts a space on both sides of every token.
            if driver != .mysql || !isTight(token, after: clean, in: text) { clean += String(gap) }
            clean += isValue ? "?" : token.text(in: text)
            start = token.range.upperBound
        }
        clean += String(text.unicodeScalars[start...])
        return SQLSecretRedactor.redact(clean.trimmingCharacters(in: .whitespacesAndNewlines), driver: driver)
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
    private static func declarationEnd(_ tokens: ArraySlice<SQLToken>, in text: String) -> Int? {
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
