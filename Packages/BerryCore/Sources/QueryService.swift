import BerryDriverKit
import Foundation
import Synchronization
import os

/// The app's single SQL execution path — grid, editor,
/// designer, import, and the future AI agent all go through here, so
/// auto-LIMIT, DangerGuard, and history only need one hook.
public enum QueryService {
 /// Default LIMIT for SELECTs without a LIMIT.
    public static let defaultAutoLimit = 1000

 /// History sink — wired once at startup by the app layer.
    nonisolated(unsafe) private static var _historySink: (any QueryHistorySink)?
    /// Shows write prompts; installed once by the app at launch.
    nonisolated(unsafe) private static var _writePrompter: (any WritePrompter)?
    private static let sinkLock = NSLock()

    /// Hears the statements of one task and those it starts, in place of the
    /// sink of the app. For tests: many run at once, and each new workspace
    /// installs a sink of its own.
    @TaskLocal static var historySinkOfTask: (any QueryHistorySink)?

    public static var historySink: (any QueryHistorySink)? {
        get {
            if let historySinkOfTask { return historySinkOfTask }
            return sinkLock.withLock { _historySink }
        }
        set { sinkLock.lock(); defer { sinkLock.unlock() }; _historySink = newValue }
    }

    /// With none installed, a statement that needs a prompt is refused on
    /// production and runs elsewhere.
    public static var writePrompter: (any WritePrompter)? {
        get { sinkLock.lock(); defer { sinkLock.unlock() }; return _writePrompter }
        set { sinkLock.lock(); defer { sinkLock.unlock() }; _writePrompter = newValue }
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
    /// such as its read-only connection, after the same auto-LIMIT, write
    /// gate and history as a statement on the session's own connection. Only
    /// statements on the session's own connection reach
    /// `SessionStateTracker`, since only they leave state there.
    ///
    /// A statement that needs a prompt runs without one only when
    /// `authorization` covers it, compared on the text before auto-LIMIT;
    /// any other statement is classified and asked about on its own.
    ///
    /// On an engine with transactions, a statement on the session's own
    /// connection waits while a `TransactionScope` runs there, once it is
    /// approved (`Session.enter`). `isBackground` marks a read the user did
    /// not ask for, whose wait is not shown.
    ///
    /// Without a runner, `autoLimit` also bounds a SELECT on an engine whose
    /// dialect has no LIMIT clause; `boundedRead` says how. An `autoLimit` of
    /// nil reads every row.
    ///
    /// `countingRows` asks for the number of rows a write changed on a
    /// connection that does not report it by itself. Not a runner: the write
    /// runs on the session's own connection and is tracked there.
    ///
    /// `run` is what the caller stops the statement by, and says afterwards
    /// what became of it. It also takes that the caller keeps no more rows. A
    /// connection that can then ends the statement on the server, if it is a
    /// single query; any other one is read to its end.
    ///
    /// `followsTransaction` is false for a statement that nobody wrote for
    /// the transaction or the settings of the session, such as a read the
    /// assistant starts by itself. It is not refused for having lost them,
    /// and leaves that refusal to the person's next statement.
    ///
    /// `parameters` has the values of the places `StatementParameters` finds
    /// in `sql`. They go to the session's own connection apart from the text,
    /// which is what is approved and recorded, and never into the history.
    ///
    /// `history` takes the entry in place of the installed sink, for a
    /// caller that makes one entry of several runs.
    public static func execute(
        _ sql: String,
        on session: Session,
        autoLimit: Int? = defaultAutoLimit,
        recordHistory: Bool = true,
        authorization: WriteAuthorization? = nil,
        isBackground: Bool = false,
        countingRows: Bool = false,
        followsTransaction: Bool = true,
        run: StatementRun? = nil,
        parameters: [TypedParameter] = [],
        history: (any QueryHistorySink)? = nil,
        via runner: StatementRunner? = nil
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        let effectiveSQL = applyAutoLimitIfNeeded(
            sql, dialect: session.dialect, driver: session.config.driver, limit: autoLimit
        )
        let bound: StatementParameters.Bound?
        do {
            bound = parameters.isEmpty
                ? nil : try StatementParameters.bind(effectiveSQL, to: parameters, driver: session.config.driver)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        return instrumented(
            sql: effectiveSQL, approvalSQL: sql, session: session, recordHistory: recordHistory,
            authorization: authorization, isBackground: isBackground, tracksSessionState: runner == nil,
            followsTransaction: followsTransaction && recordHistory && !isBackground, run: run,
            bound: bound, history: history
        ) {
            if let bound {
                guard let connection = session.connection as? any ParameterBinding else {
                    return AsyncThrowingStream { $0.finish(throwing: StatementParameters.Refusal.engine) }
                }
                return connection.execute(bound.sql, binding: bound.values, in: session.requiredDatabase)
            }
            if countingRows, let counting = session.connection as? any AffectedRowCounting {
                return counting.executeCountingRows(effectiveSQL, in: session.requiredDatabase)
            }
            return runner?(effectiveSQL) ?? boundedRead(effectiveSQL, on: session, limit: autoLimit)
        }
    }

    /// The policy the session's statements are confirmed under.
    public static func policy(for session: Session) -> ProtectionPolicy {
        ProtectionPolicy(session.protection, softDeletionConfirms: confirmsDataDeletion)
    }

    /// What `authorize` asks for these statements, so that a screen showing
    /// them can put the question on itself.
    public static func level(of statements: [String], on session: Session) -> DangerLevel {
        let target = WriteTarget(session: session, running: statements)
        return ProtectionGate.level(
            for: statements.map { DangerGuard.classify($0, driver: target.driver) },
            policy: policy(for: session), target: target
        )
    }

    /// One approval for a run of statements, asked through `presenter`,
    /// the installed prompter unless a caller passes its own. Nil when
    /// refused.
    ///
    /// `batchRepeats` has the counts after `GO` of the batches that
    /// `statements` came from, whose statements are listed as often as they
    /// run. See `WriteRequest.repeatedBatch`.
    public static func authorize(
        _ statements: [String], batchRepeats: [Int] = [], on session: Session,
        presenter: (any WritePrompter)? = writePrompter
    ) async -> WriteAuthorization? {
        let target = WriteTarget(session: session, running: statements)
        let request: WriteRequest = batchRepeats.isEmpty
            ? .sqlStatements(statements, target: target)
            : .repeatedBatch(statements, counts: batchRepeats, target: target)
        return await ProtectionGate.authorize(request, policy: policy(for: session), presenter: presenter)
    }

    /// One approval for creating an account with its grants. See
    /// `WriteRequest.accountCreation`.
    static func authorizeAccountCreation(
        _ statements: [String], highPrivileges: [String], on session: Session, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        await ProtectionGate.authorize(
            .accountCreation(
                statements, highPrivileges: highPrivileges, target: WriteTarget(session: session, running: statements)
            ),
            policy: policy(for: session), presenter: presenter
        )
    }

    /// `given` when the caller already holds one, otherwise one asked for
    /// now. Throws `DriverError.cancelled` when refused.
    public static func authorization(
        for statements: [String], on session: Session, given: WriteAuthorization?
    ) async throws -> WriteAuthorization {
        if let given { return given }
        guard let approved = await authorize(statements, on: session) else { throw DriverError.cancelled }
        return approved
    }

    /// One approval for a script run statement by statement, such as an
    /// import. The caller calls `finish()` on it once the script ends.
    /// `file` is the script itself: its start is read ahead for the dialog,
    /// and only when the session's policy asks before a script.
    public static func authorizeScript(
        named name: String, byteCount: Int64?, file: URL? = nil, on session: Session,
        presenter: (any WritePrompter)? = writePrompter
    ) async -> WriteAuthorization? {
        let policy = policy(for: session)
        var script: ScriptEstimate?
        if let file, policy.asksBeforeScripts {
            script = await SQLScriptPrescan.estimate(of: file, driver: session.config.driver)
        }
        return await ProtectionGate.authorize(
            .sqlStream(
                name: name, byteCount: byteCount, estimate: script.map(WriteEstimate.script),
                target: WriteTarget(session: session, script: script)
            ),
            policy: policy, presenter: presenter
        )
    }

    /// One approval for the inserts that bring `rowCount` rows of a data
    /// file into `table`, however many statements they take. The caller calls
    /// `finish()` on it once the import ends. The table is looked at only
    /// when the session's policy asks before such an import. Throws when that
    /// shows the import cannot run, as a lost connection does.
    static func authorizeRowImport(
        from file: CSVImporter.SourceFile?, rowCount: Int, into table: TableRef, mode: CSVImporter.Mode = .add,
        on session: Session, presenter: (any WritePrompter)?
    ) async throws -> WriteAuthorization? {
        let session = session.requiring(database: table.catalog)
        let policy = policy(for: session)
        let tableName = [table.database, table.name].compactMap { $0 }.joined(separator: ".")
        if mode != .add {
            let rows = try await Self.estimate(of: mode, rowCount: rowCount, table, named: tableName, on: session, policy: policy)
            return await ProtectionGate.authorize(
                rows, from: file, policy: policy, target: WriteTarget(session: session), presenter: presenter
            )
        }
        var estimate: WriteEstimate?
        if policy.asksBeforeScripts {
            estimate = .rowImport(RowImportEstimate(
                table: tableName, rowCount: rowCount, tableContents: try await contents(of: table, on: session)
            ))
        }
        return await ProtectionGate.authorize(
            .sqlStream(
                name: file?.name ?? tableName, byteCount: file?.byteCount, estimate: estimate,
                target: WriteTarget(session: session)
            ),
            policy: policy, presenter: presenter
        )
    }

    /// What an import that changes rows does, read as far as the question
    /// about it needs. What a replacement removes is read wherever deletions
    /// are asked about.
    private static func estimate(
        of mode: CSVImporter.Mode, rowCount: Int, _ table: TableRef, named name: String, on session: Session,
        policy: ProtectionPolicy
    ) async throws -> RowImportEstimate {
        if case .create = mode {
            return RowImportEstimate(table: name, rowCount: rowCount, tableContents: .empty, mode: mode)
        }
        guard mode == .replace, policy.protection.confirmation != .never else {
            let found: RowImportEstimate.TableContents = policy.asksBeforeScripts ? try await contents(of: table, on: session) : .unknown
            return RowImportEstimate(table: name, rowCount: rowCount, tableContents: found, mode: mode)
        }
        let present = try await count(of: table, on: session)
        var dependents: [DependentTable]?
        do {
            dependents = present == 0 ? [] : try await SchemaCatalog(session: session).dependents(of: table)
        } catch DriverError.queryFailed, DriverError.unsupported {
            dependents = nil
        }
        return RowImportEstimate(
            table: name, rowCount: rowCount, tableContents: present.map { $0 == 0 ? .empty : .holdsRows } ?? .unknown,
            mode: mode, removal: .init(rowCount: present, dependents: dependents)
        )
    }

    /// How long the count before an import may take.
    static let countLimit: Duration = .seconds(5)

    /// The rows of `table`, counted as `contents(of:on:)` looks for one. Nil
    /// when the server refuses to, and when it has not answered within
    /// `limit`. The count is then ended on the server, and the savepoint keeps
    /// the open transaction: PostgreSQL runs nothing more in one whose
    /// statement was ended
    /// (https://www.postgresql.org/docs/current/tutorial-transactions.html).
    ///
    /// Where the transaction would be lost with the count
    /// (`TransactionLosingOnStop`), `limit` does not hold and the count is
    /// waited for. Throws when the transaction was lost all the same.
    static func count(of table: TableRef, on session: Session, within limit: Duration = countLimit) async throws -> Int? {
        var options = TransactionScope.Options(recordHistory: false, work: .csvImport)
        options.joinsOnly = true
        let isOver = OSAllocatedUnfairLock(initialState: false)
        let mustFinish = OSAllocatedUnfairLock(initialState: false)
        do {
            return try await TransactionScope.run(on: session, options: options) { _ -> (Int?, TransactionScope.End) in
                let run = StatementRun()
                let losesTransaction = await session.losesTransactionOnStop()
                mustFinish.withLock { $0 = losesTransaction }
                // Starts here, since the scope may have waited for its turn.
                let timer = Task {
                    guard !losesTransaction else { return }
                    try await sleep(for: limit)
                    isOver.withLock { $0 = true }
                    _ = run.stop()
                }
                defer { timer.cancel() }
                var found: Int?
                let sql = "SELECT COUNT(*) FROM \(session.dialect.qualifiedName(of: table))"
                for try await event in execute(sql, on: session, autoLimit: nil, recordHistory: false, run: run) {
                    if case .rows(let rows) = event, case .int(let number)? = rows.first?.first { found = Int(number) }
                }
                return (found, .commit)
            }.value
        } catch let error where !Task.isCancelled && error.isCancellation && isOver.withLock({ $0 }) {
            return nil
        } catch DriverError.queryFailed(let message, let code, let fields) {
            // A refusal leaves the transaction open. A request of libSQL that
            // got no answer does not, and its error says so.
            if mustFinish.withLock({ $0 }), await !session.losesTransactionOnStop() {
                throw DriverError.queryFailed(message: message, code: code, fields: fields)
            }
            return nil
        }
    }

    /// Whether `table` holds a row, from a read of at most one. The read runs
    /// on the session's own connection, which sees what its open transaction
    /// wrote, and behind a savepoint there: on PostgreSQL a refused read
    /// would otherwise end that transaction (checked on a server by
    /// `PostgresTransactionScopeTests`).
    static func contents(of table: TableRef, on session: Session) async throws -> RowImportEstimate.TableContents {
        do {
            return try await holdsRows(table, on: session).map { $0 ? .holdsRows : .empty } ?? .unknown
        } catch DriverError.queryFailed {
            return .unknown
        }
    }

    /// As `contents(of:on:)`, and throws what the server refuses the read for.
    /// Nil where the read would return the whole table.
    static func holdsRows(_ table: TableRef, on session: Session) async throws -> Bool? {
        let session = session.requiring(database: table.catalog)
        let sql = session.dialect.selectAll(from: table, limit: nil)
        guard applyAutoLimitIfNeeded(sql, dialect: session.dialect, driver: session.config.driver, limit: 1) != sql
        else { return nil }
        var options = TransactionScope.Options(recordHistory: false, work: .csvImport)
        options.joinsOnly = true
        return try await TransactionScope.run(on: session, options: options) { _ -> (Bool, TransactionScope.End) in
            var found = false
            for try await event in execute(sql, on: session, autoLimit: 1, recordHistory: false) {
                if case .rows(let rows) = event, !rows.isEmpty { found = true }
            }
            return (found, .commit)
        }.value
    }

 /// SELECT an entire table for the grid with optional filter/sort
 /// generated via dialect, with auto-LIMIT.
    ///
    /// `check` runs before the read is sent, with the connection to itself
    /// until the read has ended. What it throws ends the stream, and nothing
    /// is sent or recorded. It asks the connection directly: a statement sent
    /// through `execute` or `SchemaCatalog` would wait for the turn this read
    /// has. Such a read is one the user did not ask for, so it waits quietly.
    ///
    /// `run` is as for `execute`.
    public static func selectAll(
        table: TableRef,
        on session: Session,
        whereClause: String? = nil,
        orderBy: (column: String, ascending: Bool)? = nil,
        limit: Int = defaultAutoLimit,
        recordHistory: Bool = true,
        run: StatementRun? = nil,
        check: (@Sendable () async throws -> Void)? = nil
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        let session = session.requiring(database: table.catalog)
        let sql = session.dialect.select(
            from: table, whereClause: whereClause, orderBy: orderBy, limit: limit
        )
        return instrumented(
            sql: sql, approvalSQL: sql, session: session, recordHistory: recordHistory, isBackground: check != nil,
            run: run, check: check
        ) {
            boundedRead(sql, on: session, limit: limit)
        }
    }

    /// Runs `sql`, whose text already carries `limit` when the dialect has a
    /// LIMIT clause. DynamoDB's has none, so there the connection is asked to
    /// stop reading instead; left to `execute`, a SELECT would read, and
    /// bill, the whole table.
    private static func boundedRead(
        _ sql: String, on session: Session, limit: Int?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        if let database = session.requiredDatabase, let switching = session.connection as? any DatabaseSwitching {
            return switching.execute(sql, in: database)
        }
        guard let limit, session.dialect.limitClause(limit).isEmpty,
              let paged = session.connection as? any PagedReading
        else { return session.connection.execute(sql) }
        return paged.executePage(sql, rowBudget: limit, resume: nil)
    }

    /// Reads up to `limit` more rows of a statement that stopped at its row
    /// limit. Not recorded in history: it continues a statement that already
    /// has its entry there.
    public static func loadMore(
        _ cursor: PageCursor, on session: Session, limit: Int = defaultAutoLimit
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        instrumented(sql: cursor.sql, approvalSQL: cursor.sql, session: session, recordHistory: false) {
            guard let paged = session.connection as? any PagedReading else {
                return AsyncThrowingStream {
                    $0.finish(throwing: DriverError.unsupported("This connection cannot continue a read"))
                }
            }
            return paged.executePage(cursor.sql, rowBudget: limit, resume: cursor)
        }
    }

    // MARK: - Write gate + history instrumentation

    /// Pass-through stream that (1) asks the write gate before a statement
    /// that needs it and (2) reports the outcome to the history sink. One
    /// hook covers every SQL path in the app. The sink gets the statement and
    /// its error with the passwords masked. The inner stream is built
    /// lazily, so drivers start no work before the statement is approved.
    /// `approvalSQL` is the text as written, before auto-LIMIT, which is
    /// what an approval names and what a prompt shows.
    private static func instrumented(
        sql: String,
        approvalSQL: String,
        session: Session,
        recordHistory: Bool = true,
        authorization: WriteAuthorization? = nil,
        isBackground: Bool = false,
        tracksSessionState: Bool = true,
        followsTransaction: Bool = false,
        run: StatementRun? = nil,
        bound: StatementParameters.Bound? = nil,
        history: (any QueryHistorySink)? = nil,
        check: (@Sendable () async throws -> Void)? = nil,
        makeInner: @escaping @Sendable () -> AsyncThrowingStream<ResultEvent, Error>
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        let profileID = session.profileID
        let sessionID = session.id
        let driver = session.config.driver
        let run = run ?? StatementRun()
 // also honor the connection's history switch, not just the
        // per-call opt-out used by background harvesters.
        let shouldRecord = recordHistory && session.recordHistory
        // Asked after a run on the session's own connection that can have
        // changed its transaction, and after every failed one, because an
        // error can end a transaction or leave one open without a keyword
        // saying so. A run on another connection leaves nothing on this one,
        // so it asks nothing. The driver is asked directly, not through
        // `execute`, so the question never enters the history.
        //
        // A connection that has to send statements to find out is asked only
        // when the statement can have ended the user's transaction without
        // saying so.
        return PacedStream.make { continuation in
            let task = Task {
                var startedAt = Date()
                let clock = ContinuousClock()
                var began = clock.now
                var rowCount = 0
                var sawRows = false
                // Set once the statement is about to be sent.
                var startedIn: StatementDatabase?
                var reported: String?
                // Set once it has ended, before the server is asked what it
                // left.
                var took: Duration?
                var before: (rollbacks: Int, isOpen: Bool)?
                // Set for a statement without an answer that can have saved
                // the transaction it ran in.
                var isTransactionEndUnknown = false
                // Set for a stopped or failed one that can have saved it
                // before. It matters only when the transaction is gone, or
                // when the one that is open now can be the next.
                var mayHaveCommitted = false

                func report(
                    _ status: ExecutedStatement.Status, error: String? = nil, transaction: ExecutedStatement.Transaction? = nil
                ) {
 // Background metadata harvesters (stats, EXPLAIN plans)
 // opt out so they don't masquerade as user history;
 // lets a connection disable history entirely.
                    let database = startedIn.map {
                        StatementDatabase.ofStatement(before: $0, after: .current(of: session), reported: reported)
                    } ?? .unknown
                    run.database.withLock { $0 = database }
                    guard shouldRecord else { return }
                    (history ?? historySink)?.record(ExecutedStatement(
                        profileID: profileID,
                        sql: SQLSecretRedactor.redact(sql, driver: driver),
                        startedAt: startedAt,
                        duration: took ?? clock.now - began,
                        status: status,
                        rowCount: sawRows ? rowCount : nil,
                        errorMessage: error.map {
                            let message = SQLSecretRedactor.redact(message: $0, of: [sql], driver: driver)
                            return bound?.masked(message) ?? message
                        },
                        database: database.name,
                        sessionID: sessionID,
                        transaction: transaction
                    ))
                }

                /// Whether the text can end a transaction itself: MySQL
                /// commits the open one before DDL
                /// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html),
                /// and a COMMIT can be stopped after it went through.
                func canEndTransaction() -> Bool {
                    SingleQuery(sql, driver: driver, leads: ["SELECT", "INSERT", "UPDATE", "DELETE", "MERGE"])?.mayLeadOn != false
                }

                /// Whether the text has a COMMIT beside other statements,
                /// which can have gone through before one of them failed. A
                /// COMMIT alone that the server refuses has saved nothing.
                func holdsCommitAmongOthers() -> Bool {
                    let statements = SQLLexer.lex(sql, driver: driver).statements
                    let isUnseparated = driver == .sqlserver && statements.first?.transactSQLBoundaries.isEmpty == false
                    guard statements.count > 1 || isUnseparated else { return false }
                    return statements.contains { statement in
                        let words = statement.tokens.filter { $0.kind == .word }.map { $0.text(in: sql).uppercased() }
                        return words.first == "END" || words.contains("COMMIT")
                    }
                }

                /// Whether a transaction that is open behind the text can be
                /// another than the one before it: with autocommit off the
                /// server opens the next by itself, and COMMIT AND CHAIN and
                /// `COMMIT; BEGIN` do it too.
                func canOpenNextTransaction() -> Bool {
                    if SessionStateTracker.shared.state(for: sessionID).isAutocommitOff { return true }
                    if session.dialect.transactions.boundary(sql) == .opens { return true }
                    return SessionStateTracker.effects(of: sql, driver: driver).contains(.beginsTransaction)
                }

                func recordServerTransactionState(afterFailure: Bool) async {
                    // One whose connection is lost has no transaction left.
                    guard tracksSessionState, session.tunnel?.isConnected != false else { return }
                    let stateReporter = session.connection as? any TransactionStateReporting
                    let tracker = SessionStateTracker.shared
                    let undone = tracker.undoneCount(for: sessionID)
                    var serverState = ServerTransactionState.unknown
                    // In a task of its own, since a stopped statement's is
                    // cancelled.
                    if let stateReporter { serverState = await Task { await stateReporter.serverTransactionState() }.value }
                    if serverState == .unknown, tracker.holdsUsersTransaction(sessionID: sessionID),
                       session.dialect.transactions.mayEndTransactionUnannounced(sql, failed: afterFailure) {
                        serverState = await session.probedTransactionState()
                    }
                    tracker.recordServerTransactionState(serverState, sessionID: sessionID, afterFailure: afterFailure)
                    let isGone = tracker.undoneCount(for: sessionID) != undone
                    run.hasUndoneTransaction.store(isGone && !canEndTransaction(), ordering: .relaxed)
                }

                // A statement copied from history holds the mask instead of
                // its password, and the server would set the mask.
                if SQLSecretRedactor.setsMask(approvalSQL, driver: driver) {
                    continuation.finish(throwing: DriverError.passwordMasked)
                    return
                }

                if let refusal = readOnlyRefusal(of: sql, on: session) {
                    continuation.finish(throwing: DriverError.refusedReadOnly(refusal))
                    return
                }

                if tracksSessionState, !session.canSend {
                    let refusal = DriverError.notSent(.connectionDown)
                    history?.transactionEndedUnknown(sessionID: sessionID)
                    report(.failed, error: refusal.localizedDescription)
                    continuation.finish(throwing: refusal)
                    return
                }

                // The run can be stopped before this task starts, or while
                // the question is open.
                var asked = policy(for: session)
                guard await isApproved(approvalSQL, on: session, authorization: authorization), !Task.isCancelled else {
                    report(run.cancellation())
                    continuation.finish(throwing: DriverError.cancelled)
                    return
                }

                // The settings that `sql` changes, read only when a lost one
                // holds the user's next statement back.
                var settingAgain: [String] = []
                var onlySets = false
                if followsTransaction, session.gate.holdsBackForSettings {
                    settingAgain = SessionStateTracker.settings(changedBy: sql, driver: driver)
                    onlySets = SessionSettingReader.onlySets(sql, driver: driver)
                }
                let hold: SessionGate.Hold?
                do {
                    hold = tracksSessionState
                        ? try await session.enter(
                            .statement, alone: check != nil, quietly: isBackground,
                            followsTransaction: followsTransaction, settingAgain: settingAgain, onlySets: onlySets) : nil
                } catch {
                    if error.endsWithConnection { history?.transactionEndedUnknown(sessionID: sessionID) }
                    if error.isCancellation {
                        report(run.cancellation())
                    } else {
                        report(.failed, error: error.localizedDescription)
                    }
                    continuation.finish(throwing: error)
                    return
                }
                // The next in line must find what this statement recorded,
                // and whoever reads the end of the stream that it has left.
                func finish(throwing error: (any Error)? = nil) {
                    if error != nil { _ = settleTransaction(succeeded: false) }
                    hold?.leave()
                    continuation.finish(throwing: error)
                }
                /// Whether the connection this was sent on is gone. Inside a
                /// scope the turn is the scope's.
                func wasLost() -> Bool { hold?.isLost ?? SessionGate.held.contains(where: \.isLost) }
                /// What the statement left of the transaction, told to the
                /// history for the statements that ran in it before. Also
                /// for one that is itself not recorded, such as the COMMIT
                /// of a script.
                func settleTransaction(succeeded: Bool) -> ExecutedStatement.Transaction? {
                    guard tracksSessionState, session.recordHistory else { return nil }
                    let tracker = SessionStateTracker.shared
                    let rollbacks = tracker.rollbackCount(for: sessionID)
                    let isOpen = tracker.openTransactionOrigin(for: sessionID) != nil
                    // Looked at after the tracker: the turns are lost before
                    // it forgets the transaction. `suspend` tells the
                    // installed sink, which can hold statements of the next
                    // transaction by now, so only `history` is told here.
                    if wasLost() {
                        history?.transactionEndedUnknown(sessionID: sessionID)
                        return nil
                    }
                    guard let before else { return nil }
                    let isUndone = rollbacks != before.rollbacks
                    // Whether a transaction is open now does not tell how the
                    // one before it ended.
                    let isUnknown = isTransactionEndUnknown || mayHaveCommitted && (isUndone || canOpenNextTransaction())
                    if before.isOpen, isUnknown {
                        (history ?? historySink)?.transactionEndedUnknown(sessionID: sessionID)
                        return nil
                    }
                    let isSavedByServer = succeeded && !isUndone && session.dialect.transactions.savesSchemaChange(sql)
                    if isUndone || before.isOpen && (!isOpen || isSavedByServer) {
                        (history ?? historySink)?.transactionEnded(sessionID: sessionID, isSaved: !isUndone)
                    }
                    // A change behind the ROLLBACK is not undone by it.
                    if isUndone { return SchemaStatement.changes(in: sql, driver: driver).isEmpty ? .undone : nil }
                    return isOpen && !isSavedByServer ? .open : .saved
                }
                do {
                    try await check?()
                    // The mode may have been turned on while this waited.
                    if let refusal = readOnlyRefusal(of: sql, on: session) { throw DriverError.refusedReadOnly(refusal) }
                    // And so may a stricter level, for which it was not asked.
                    while case let now = policy(for: session), !now.isMet(by: asked) {
                        asked = now
                        guard await isApproved(approvalSQL, on: session, authorization: authorization), !Task.isCancelled else {
                            report(run.cancellation())
                            throw DriverError.cancelled
                        }
                    }
                    // The connection can have been replaced while the question
                    // was open.
                    if tracksSessionState, wasLost() { throw DriverError.notSent(.connectionDown) }
                    // Sent for a reader that is gone, the statement would be
                    // cancelled on the server, which on PostgreSQL aborts
                    // the user's transaction.
                    if check != nil, Task.isCancelled { throw DriverError.cancelled }
                } catch {
                    finish(throwing: error)
                    return
                }
                guard run.begin(sql, driver: driver) else {
                    report(run.cancellation())
                    finish(throwing: DriverError.cancelled)
                    return
                }
                let number = tracksSessionState ? session.noteSending(sql) : nil
                /// What a lost connection left open is noted already, and an
                /// answer that comes later says nothing about the new one.
                func noteEnd(isAnswered: Bool) {
                    if let number, !wasLost() { session.noteEnd(of: number, isAnswered: isAnswered) }
                }
                // The history ranks statements by how long the server took.
                startedAt = Date()
                began = clock.now
                startedIn = .current(of: session)
                if tracksSessionState {
                    let tracker = SessionStateTracker.shared
                    before = (tracker.rollbackCount(for: sessionID), tracker.openTransactionOrigin(for: sessionID) != nil)
                }

                do {
                    var hasEnded = false
                    for try await event in run.handOver(makeInner) {
                        switch event {
                        case .columns: break
                        case .rows(let batch):
                            sawRows = true
                            rowCount += batch.count
                        case .complete(let stats):
                            hasEnded = true
                            reported = stats.database
                        }
                        continuation.yield(event)
                        // A result read as fast as the driver delivers it
                        // would wait here, whole, for a slower reader.
                        await continuation.room()
                    }
                    // The stream of a cancelled task ends without an error, as
                    // a finished one does.
                    if !hasEnded, Task.isCancelled { throw DriverError.cancelled }
                    took = clock.now - began
                    let status = run.succeed()
                    // An answer that arrives after the connection was lost
                    // says nothing about the new one.
                    if tracksSessionState, !wasLost() {
                        let tracker = SessionStateTracker.shared
                        switch tracker.recordSucceeded(sql, sessionID: sessionID, driver: driver) {
                        case .nothing:
                            break
                        case .whetherItChanged:
                            await recordServerTransactionState(afterFailure: false)
                        case .whatRan(let readings):
                            // Asked also with no transaction known to be
                            // open. A scope finds out for itself.
                            let isScopes = tracker.isScopeRunning(sessionID: sessionID)
                            let serverState = isScopes ? .unknown : await session.probedTransactionState()
                            tracker.recordAnswer(serverState, to: readings, sessionID: sessionID)
                        }
                        noteEnd(isAnswered: true)
                        if !settingAgain.isEmpty { session.gate.settle(settings: settingAgain) }
                    }
                    report(status, transaction: settleTransaction(succeeded: true))
                    finish()
                } catch let sent as DriverError {
                    let translated = bound?.translated(sent) ?? sent
                    let isWrite = !SQLReadProof.isPortablyReadOnly(sql, driver: driver)
                    let error = session.tunnel.interruption(of: translated, isWrite: isWrite, wasLost: wasLost())
                    // A cancelled statement can have run all the same.
                    noteEnd(isAnswered: !error.isLostConnection && !error.isCancellation)
                    if case .cancelled = error {
                        report(run.cancellation())
                        mayHaveCommitted = canEndTransaction()
                    } else {
                        let status = ExecutedStatement.Status(endedBy: error)
                        let isLost = if case .connectionLost = error { true } else { false }
                        // One that is unconfirmed says by itself that its end
                        // is not known. Marked as open, it would be settled
                        // with the next transaction of the session.
                        let transaction: ExecutedStatement.Transaction? = isLost && status == .failed ? .open : nil
                        report(status, error: error.localizedDescription, transaction: transaction)
                        // Inside a transaction this is said of a text that
                        // can end it, or of a write whose connection is gone,
                        // and the transaction with it.
                        isTransactionEndUnknown = error.isWriteOutcomeUnknown
                        mayHaveCommitted = session.dialect.transactions.mayCommitImplicitly(sql) || holdsCommitAmongOthers()
                    }
                    if tracksSessionState, case .commitRolledBack = error {
                        // The answer itself says what became of the
                        // transaction.
                        SessionStateTracker.shared.recordRolledBackCommit(sql, sessionID: sessionID)
                    } else {
                        await recordServerTransactionState(afterFailure: true)
                    }
                    if case .databaseChanged = error {
                        // Reads that follow are not part of this statement's scope.
                        SessionGate.$held.withValue([]) { session.onDatabaseChanged?() }
                    }
                    finish(throwing: error)
                } catch {
                    noteEnd(isAnswered: false)
                    report(.failed, error: error.localizedDescription)
                    await recordServerTransactionState(afterFailure: true)
                    finish(throwing: error)
                }
            }
            continuation.onTermination { termination in
                if case .cancelled = termination {
                    run.leave()
                    task.cancel()
                }
            }
        }
    }

    private static func readOnlyRefusal(of sql: String, on session: Session) -> ReadOnlyRefusal? {
        session.protection.isReadOnly ? ReadOnlyMode.refusal(of: sql, driver: session.config.driver) : nil
    }

    /// True when `sql` needs no prompt, is covered by `authorization`, or
    /// is approved now on its own.
    private static func isApproved(_ sql: String, on session: Session, authorization: WriteAuthorization?) async -> Bool {
        let policy = policy(for: session)
        let target = WriteTarget(session: session, running: [sql])
        let operations = DangerGuard.classify(sql, driver: target.driver)
        let level = ProtectionGate.level(for: [operations], policy: policy, target: target)
        if level == .safe { return true }
        if let authorization, authorization.covers(sql, operations: operations, sessionID: session.id, policy: policy) {
            return true
        }
        let prompt = WritePrompt(
            level: level, operations: operations, scriptName: nil, byteCount: nil,
            target: target, protection: policy.protection
        )
        return await ProtectionGate.approves(prompt, policy: policy, presenter: writePrompter)
    }

    // MARK: - Auto-LIMIT

    /// The text of `limited`.
    package static func applyAutoLimitIfNeeded(
        _ sql: String, dialect: any SQLDialect, driver: DriverID?, limit: Int?
    ) -> String {
        limited(sql, dialect: dialect, driver: driver, limit: limit).sql
    }

    /// Adds the row limit to a single SELECT, and only where the server takes
    /// it there: `sql` comes back as written when it has a limit of its own,
    /// changes or stores rows, or ends in a clause that no limit may follow.
    /// Only words outside parentheses, literals and comments count.
    package static func limited(
        _ sql: String, dialect: any SQLDialect, driver: DriverID?, limit: Int?
    ) -> LimitedStatement {
        guard let limit, let query = SingleQuery(sql, driver: driver) else { return LimitedStatement(sql: sql) }
        let (text, end, words) = (query.text, query.end, query.words)
        let clauses = Set(words + zip(words, words.dropFirst()).map { "\($0) \($1)" })
        let asWritten = LimitedStatement(sql: sql, rowsToKeep: clauses.isDisjoint(with: ownBounds) ? limit : nil)
        guard clauses.isDisjoint(with: dialect.limitBlockers) else { return asWritten }

        var clause = dialect.limitClause(limit)
        if dialect.requiresOrderByForLimit(), !clauses.contains("ORDER BY") {
            // The server sorts these only by the columns they return. The first
            // one can be sorted by where rows are compared, which UNION ALL does
            // not: it also returns xml.
            guard !clauses.contains("UNION ALL") else { return asWritten }
            let comparesRows = !clauses.isDisjoint(with: ["SELECT DISTINCT", "UNION", "EXCEPT", "INTERSECT"])
            clause = "ORDER BY \(comparesRows ? "1" : "(SELECT NULL)") " + clause
        }
        // A comment at the end can reach to the end of its line.
        let endsInComment = !text.unicodeScalars[query.lastWordEnd..<end].allSatisfy(\.properties.isWhitespace)
        let body = String(text.unicodeScalars[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return LimitedStatement(
            sql: body + (endsInComment ? "\n" : " ") + clause + String(text.unicodeScalars[end...]), addedLimit: limit
        )
    }

    /// A query with one of these says itself how many rows it returns, or
    /// returns one text cut into rows
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/json/format-query-results-as-json-with-for-json-sql-server).
    private static let ownBounds: Set<String> = [
        "TOP", "LIMIT", "FETCH FIRST", "FETCH NEXT", "FOR JSON", "FOR XML",
    ]
}

/// SQL text that is one query and nothing else, as far as its words tell.
/// `SELECT INTO` is one as well: it returns no rows to limit or to stop at.
struct SingleQuery {
    /// Without the whitespace around it.
    let text: String
    /// Where the query ends in `text`, before a `;` that closes it.
    private(set) var end: String.Index
    /// Where its last token ends. A comment can follow.
    let lastWordEnd: String.Index
    let words: [String]

    /// Nil for anything else, or for what does not start as one of `leads`,
    /// for another kind of statement.
    init?(_ sql: String, driver: DriverID?, leads: Set<String> = ["SELECT"]) {
        text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        let lexed = SQLLexer.lex(text, driver: driver)
        // Without a `;`, a second statement can follow on SQL Server only.
        // MySQL can skip the SELECT of `/*!99999 SELECT 1 */ DELETE FROM t`.
        let needsOneStatement = driver == .sqlserver || lexed.hazards.contains(.executableComment)
        guard lexed.statements.count == 1, let statement = lexed.statements.first,
              !needsOneStatement || statement.transactSQLBoundaries.isEmpty, !lexed.hazards.contains(.unterminated)
        else { return nil }

        var tokens = statement.tokens
        end = text.endIndex
        if let last = tokens.last, last.kind == .punctuation(";") {
            end = last.range.lowerBound
            tokens.removeLast()
        }
        words = Self.keywords(of: tokens, in: text)
        // A WITH can open a change, and MySQL would take the limit there and
        // leave the other rows unchanged.
        guard let last = tokens.last, let first = words.first, first == "WITH" || leads.contains(first),
              let lead = words.first(where: ["SELECT", "INSERT", "UPDATE", "DELETE", "MERGE"].contains),
              leads.contains(lead)
        else { return nil }
        lastWordEnd = last.range.upperBound
    }

    /// Whether a T-SQL statement may follow the query that marks no boundary.
    /// Most of these words are not reserved there and can be names as well.
    var mayLeadOn: Bool { !Self.unclearLeads.isDisjoint(with: words) }

    private static let unclearLeads: Set<String> = [
        "THROW", "SEND", "RECEIVE", "GET", "MOVE", "CONVERSATION", "ENABLE", "DISABLE", "BREAK", "CONTINUE", "LINENO",
        "DUMP", "LOAD",
    ]

    /// The words outside parentheses, uppercased, without those that can only
    /// be names: after a dot or an AS. A comma stays, so that no pair of words
    /// reaches over it.
    private static func keywords(of tokens: [SQLToken], in text: String) -> [String] {
        var words: [String] = []
        var namesNext = false
        for token in tokens where token.depth == 0 {
            let word = token.kind == .word ? token.text(in: text).uppercased() : nil
            if let word, !namesNext { words.append(word) }
            if token.kind == .punctuation(",") { words.append(",") }
            namesNext = word == "AS" || token.kind == .punctuation(".")
        }
        return words
    }
}

/// A statement as it is sent under a row limit.
package struct LimitedStatement {
    package let sql: String
    /// The limit `sql` carries, nil where none was added.
    package var addedLimit: Int?
    /// How many rows of the result to keep, where a query was to be limited
    /// and could not be.
    package var rowsToKeep: Int?
}
