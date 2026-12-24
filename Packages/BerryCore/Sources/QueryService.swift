import BerryDriverKit
import Foundation

/// The app's single SQL execution path — grid, editor,
/// designer, import, and the future AI agent all go through here, so
/// auto-LIMIT, DangerGuard, and history only need one hook.
public enum QueryService {
 /// Default LIMIT for SELECTs without a LIMIT.
    public static let defaultAutoLimit = 1000

 /// History sink — wired once at startup by the app layer.
    nonisolated(unsafe) private static var _historySink: (any QueryHistorySink)?
 /// Danger confirmation gate — wired once by the UI layer.
    nonisolated(unsafe) private static var _dangerConfirmer: (any DangerConfirmer)?
    private static let sinkLock = NSLock()

    public static var historySink: (any QueryHistorySink)? {
        get { sinkLock.lock(); defer { sinkLock.unlock() }; return _historySink }
        set { sinkLock.lock(); defer { sinkLock.unlock() }; _historySink = newValue }
    }

    public static var dangerConfirmer: (any DangerConfirmer)? {
        get { sinkLock.lock(); defer { sinkLock.unlock() }; return _dangerConfirmer }
        set { sinkLock.lock(); defer { sinkLock.unlock() }; _dangerConfirmer = newValue }
    }

 /// User switch for the soft data-deletion confirms — production
 /// rules are NOT affected by this.
    nonisolated(unsafe) private static var _confirmsDataDeletion = true
    public static var confirmsDataDeletion: Bool {
        get { sinkLock.lock(); defer { sinkLock.unlock() }; return _confirmsDataDeletion }
        set { sinkLock.lock(); defer { sinkLock.unlock() }; _confirmsDataDeletion = newValue }
    }

    /// Runs one statement on a connection other than the session's own.
    public typealias StatementRunner = @Sendable (String) -> AsyncThrowingStream<ResultEvent, Error>

    /// `via` sends the statement to another connection of the same session,
    /// such as its read-only connection, after the same auto-LIMIT, danger
    /// gate and history as a statement on the session's own connection. Only
    /// statements on the session's own connection reach
    /// `SessionStateTracker`, since only they leave state there.
    public static func execute(
        _ sql: String,
        on session: Session,
        autoLimit: Int? = defaultAutoLimit,
        recordHistory: Bool = true,
        dangerPreconfirmed: Bool = false,
        via runner: StatementRunner? = nil
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        let driver = session.config.driver
        let effectiveSQL = applyAutoLimitIfNeeded(sql, dialect: session.dialect, driver: driver, limit: autoLimit)
        // Sent without a limit, the statement could return more rows than fit
        // in memory.
        let needsRowCap = autoLimit != nil && effectiveSQL == sql && statesNoRowCount(sql, driver: driver)
        return instrumented(
            sql: effectiveSQL, session: session, rowCap: needsRowCap ? autoLimit : nil, recordHistory: recordHistory,
            dangerPreconfirmed: dangerPreconfirmed, tracksSessionState: runner == nil
        ) {
            runner?(effectiveSQL) ?? session.connection.execute(effectiveSQL)
        }
    }

 /// SELECT an entire table for the grid with optional filter/sort
 /// generated via dialect, with auto-LIMIT.
    public static func selectAll(
        table: TableRef,
        on session: Session,
        whereClause: String? = nil,
        orderBy: (column: String, ascending: Bool)? = nil,
        limit: Int = defaultAutoLimit
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        let sql = session.dialect.select(
            from: table, whereClause: whereClause, orderBy: orderBy, limit: limit
        )
        return instrumented(sql: sql, session: session) {
            session.connection.execute(sql)
        }
    }

 // MARK: - Danger gate + history instrumentation

    /// Pass-through stream that (1) gates dangerous statements behind the
    /// confirmer and (2) reports the outcome to the history sink. One hook
    /// covers every SQL path in the app. The inner stream is built
    /// LAZILY — drivers must not start work before the user confirms.
    ///
    /// The rows of a result after the first `rowCap` are read and dropped.
    /// The read is not stopped there: that would cancel the statement, which
    /// on PostgreSQL aborts the user's open transaction.
    private static func instrumented(
        sql: String,
        session: Session,
        rowCap: Int? = nil,
        recordHistory: Bool = true,
        dangerPreconfirmed: Bool = false,
        tracksSessionState: Bool = true,
        makeInner: @escaping @Sendable () -> AsyncThrowingStream<ResultEvent, Error>
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        let profileID = session.profileID
        let sessionID = session.id
 // also honor the connection's history switch, not just the
        // per-call opt-out used by background harvesters.
        let shouldRecord = recordHistory && session.recordHistory
        // Asked after every run on the session's own connection, failed runs
        // included, because an error can end a transaction or leave one open
        // without a keyword saying so. A run on another connection leaves
        // nothing on this one, so it asks nothing.
        let stateReporter = tracksSessionState ? session.connection as? any TransactionStateReporting : nil
 // Soft data-deletion confirms: skipped when the user turned
        // them off, or when the whole run was already confirmed in one summary
 // dialog. Production rules never downgrade.
        let classified = DangerGuard.classify(sql, isProduction: session.isProduction)
        let danger: DangerLevel
        if case .confirm(let reason) = classified, reason.isSoftDataDeletion,
           dangerPreconfirmed || !confirmsDataDeletion {
            danger = .safe
        } else {
            danger = classified
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                let startedAt = Date()
                let clock = ContinuousClock()
                let began = clock.now
                var rowCount = 0
                var sawRows = false
                var columns: [ColumnMeta] = []
                var kept = 0

                func report(_ status: ExecutedStatement.Status, error: String? = nil) {
 // Background metadata harvesters (stats, EXPLAIN plans)
 // opt out so they don't masquerade as user history;
 // lets a connection disable history entirely.
                    guard shouldRecord else { return }
                    historySink?.record(ExecutedStatement(
                        profileID: profileID,
                        sql: sql,
                        startedAt: startedAt,
                        duration: clock.now - began,
                        status: status,
                        rowCount: sawRows ? rowCount : nil,
                        errorMessage: error
                    ))
                }

                func recordServerTransactionState() async {
                    guard let stateReporter else { return }
                    let serverState = await stateReporter.serverTransactionState()
                    SessionStateTracker.shared.recordServerTransactionState(serverState, sessionID: sessionID)
                }

                var isApproved = true
                if danger != .safe, let confirmer = dangerConfirmer {
                    isApproved = await confirmer.confirm(danger, sql: sql)
                }
                // The run can be stopped before this task starts, or while
                // the question is open.
                guard isApproved, !Task.isCancelled else {
                    report(.cancelled)
                    continuation.finish(throwing: DriverError.cancelled)
                    return
                }

                do {
                    for try await var event in makeInner() {
                        if case .columns(let metas) = event, metas != columns {
                            columns = metas
                            kept = 0
                        }
                        if let rowCap, case .rows(let batch) = event {
                            guard kept < rowCap else { continue }
                            let first = Array(batch.prefix(rowCap - kept))
                            event = .rows(first)
                            kept += first.count
                        }
                        if case .rows(let batch) = event {
                            sawRows = true
                            rowCount += batch.count
                        }
                        continuation.yield(event)
                    }
                    report(.success)
                    if tracksSessionState {
                        SessionStateTracker.shared.recordSucceeded(sql, sessionID: sessionID)
                    }
                    await recordServerTransactionState()
                    continuation.finish()
                } catch let error as DriverError {
                    if case .cancelled = error {
                        report(.cancelled)
                    } else {
                        report(.failed, error: error.localizedDescription)
                    }
                    await recordServerTransactionState()
                    continuation.finish(throwing: error)
                } catch {
                    report(.failed, error: error.localizedDescription)
                    await recordServerTransactionState()
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { termination in
                if case .cancelled = termination {
                    task.cancel()
                }
            }
        }
    }

    // MARK: - Auto-LIMIT

    /// Add a LIMIT to a single SELECT that has none. Simple token-level check;
    /// it does not parse the SQL.
    static func applyAutoLimitIfNeeded(
        _ sql: String, dialect: any SQLDialect, driver: DriverID, limit: Int?
    ) -> String {
        guard let limit, let query = queryWithoutLimit(sql), takesLimit(query, driver: driver) else { return sql }

        // T-SQL's OFFSET...FETCH (SQL Server's limitClause) requires an
        // ORDER BY — a plain `SELECT * FROM t` has none, so append a no-op
        // sort key first rather than emit a statement that fails to parse.
        // A real ORDER BY already present (e.g. a sorted grid column) is left
        // untouched — adding a second one would itself be a syntax error.
        var orderByPrefix = ""
        if dialect.requiresOrderByForLimit(), !outerClauses(of: query, driver: driver).contains("ORDER BY") {
            orderByPrefix = "ORDER BY (SELECT NULL) "
        }

        let isTerminated = sql.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(";")
        // Behind a comment on the last line the limit would be part of it.
        let lastLine = query.components(separatedBy: "\n").last ?? ""
        let gap = lastLine.contains("--") || lastLine.contains("#") ? "\n" : " "
        return query + gap + orderByPrefix + dialect.limitClause(limit) + (isTerminated ? ";" : "")
    }

    /// `sql` without a `;` at its end, when it is one SELECT or WITH that does
    /// not hold the word LIMIT.
    private static func queryWithoutLimit(_ sql: String) -> String? {
        var trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix(";") {
            trimmed = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lowered = trimmed.lowercased()
        guard !trimmed.contains(";"), lowered.hasPrefix("select") || lowered.hasPrefix("with") else { return nil }
        let tokens = lowered.split(whereSeparator: { $0.isWhitespace || $0 == "(" || $0 == ")" })
        return tokens.contains("limit") ? nil : trimmed
    }

    /// Whether the server takes a limit after this SELECT or WITH and still
    /// does the same. In doubt it does not. MySQL and SQLite would take one
    /// after `WITH … UPDATE` and leave the other rows unchanged, and with INTO
    /// only that many rows would be stored.
    private static func takesLimit(_ sql: String, driver: DriverID) -> Bool {
        let text = withoutLiterals(sql, driver: driver)
        // A quote that is left opens a literal this did not understand.
        guard !text.contains(where: { "'\"`".contains($0) }) else { return false }
        let everyWord = words(of: text)
        let changes: Set<String> = ["INSERT", "UPDATE", "DELETE", "MERGE"]
        if everyWord.first == "WITH", !changes.isDisjoint(with: everyWord) { return false }

        let outer = outerClauses(of: sql, driver: driver)
        var blockers: Set<String> = ["INTO", "FETCH FIRST", "FETCH NEXT"]
        switch driver {
        case .mysql:
            blockers.formUnion(["FOR UPDATE", "FOR SHARE", "LOCK IN", "PROCEDURE", "OFFSET ROW", "OFFSET ROWS"])
        case .sqlserver:
            blockers.formUnion([
                "TOP", "OFFSET ROW", "OFFSET ROWS", "FOR JSON", "FOR XML", "FOR BROWSE", "OPTION", "NEXT VALUE",
            ])
            if !outer.contains("ORDER BY") {
                // The server sorts these only by columns they return.
                blockers.formUnion(["SELECT DISTINCT", "UNION", "EXCEPT", "INTERSECT"])
                if clauses(of: text).contains("ORDER BY") { return false }
            }
        default:
            break
        }
        return outer.isDisjoint(with: blockers)
    }

    /// Whether `sql` is a query that does not say how many rows it wants. The
    /// server sends the one text of FOR JSON and FOR XML cut into rows.
    private static func statesNoRowCount(_ sql: String, driver: DriverID) -> Bool {
        guard let query = queryWithoutLimit(sql) else { return false }
        return outerClauses(of: query, driver: driver).isDisjoint(with: ["TOP", "FETCH", "FOR JSON", "FOR XML"])
    }

    private static func outerClauses(of sql: String, driver: DriverID) -> Set<String> {
        clauses(of: outsideParentheses(withoutLiterals(sql, driver: driver)))
    }

    /// `sql` with a `?` for each string, quoted name and comment.
    private static func withoutLiterals(_ sql: String, driver: DriverID) -> String {
        let pattern = switch driver {
        case .mysql: #"'(?:[^'\\]|\\[\s\S])*+'|"(?:[^"\\]|\\[\s\S])*+"|`[^`]*+`|#[^\n]*+|--(?=\s|$)[^\n]*+"#
        case .sqlserver: #"'[^']*+'|"[^"]*+"|\[[^\]]*+\]|--[^\n]*+"#
        default: #"'[^']*+'|"[^"]*+"|`[^`]*+`|--[^\n]*+"#
        }
        return sql.replacingOccurrences(of: pattern + #"|/\*[\s\S]*?\*/"#, with: " ? ", options: .regularExpression)
    }

    private static func outsideParentheses(_ text: String) -> String {
        var text = text
        while true {
            let shorter = text.replacingOccurrences(of: #"\([^()]*+\)"#, with: " ? ", options: .regularExpression)
            if shorter == text { return text }
            text = shorter
        }
    }

    /// Uppercased and without numbers. A name with a qualifier is one word.
    private static func words(of text: String) -> [String] {
        text.uppercased().split { !($0.isLetter || $0.isNumber || "_.@#$".contains($0)) }
            .filter { $0.first?.isNumber == false }.map(String.init)
    }

    /// The words and the pairs of neighbours.
    private static func clauses(of text: String) -> Set<String> {
        let words = words(of: text)
        return Set(words + zip(words, words.dropFirst()).map { "\($0) \($1)" })
    }
}
