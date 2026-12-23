import BerryDriverKit
import Foundation

extension Session {
    /// Whether statements of this session can run as one transaction. The
    /// driver has to report transactions and its dialect has to spell them.
    public var supportsTransactions: Bool {
        capabilities.transactions && dialect.transactions.support == .sql
    }

    /// Whether the server holds a transaction open on the session's own
    /// connection, `.unknown` when the connection cannot tell. A server can
    /// end a transaction on its own, so the statements sent do not say.
    func serverTransactionState() async -> ServerTransactionState {
        guard let reporter = connection as? any TransactionStateReporting else { return .unknown }
        return await reporter.serverTransactionState()
    }

    /// The same, asked with statements on a connection that has no other way
    /// (`TransactionStateProbing`), so only where the answer is in doubt. In
    /// a task of its own: a caller that was cancelled needs the answer too.
    func probedTransactionState() async -> ServerTransactionState {
        guard let prober = connection as? any TransactionStateProbing else { return .unknown }
        return await Task { await prober.probeTransactionState() }.value
    }
}

/// Runs statements as one transaction and is the only place that sends the
/// statements opening and ending it for the grid, the designers and the
/// imports. `TransactionController`, whose transaction outlives a call, takes
/// the same statements from the dialect.
///
/// A transaction the user already holds open stays the user's: the scope then
/// runs inside it behind a savepoint, sends no COMMIT and no ROLLBACK of its
/// own, and what it ran becomes permanent only when the user commits.
///
/// A scope promises no more than the engine keeps. On an engine without
/// transactions, or for schema changes on one that commits each of them, it
/// opens none and `Outcome.isAtomic` is false.
public enum TransactionScope {
    public enum End: Sendable {
        case commit
        case rollback
    }

    public struct Options: Sendable {
        /// Opens a transaction around the run where the engine has them, or
        /// joins the one that is open.
        /// Off, each statement stands on its own and may itself control
        /// transactions, as in a script imported without wrapping.
        public var opensTransaction: Bool
        /// The statements are schema changes. On an engine where those
        /// commit the open transaction none is opened, since its rollback
        /// would undo nothing.
        public var changesSchema: Bool
        /// Undoes a failed statement alone, through a savepoint, and goes on,
        /// so a run reports every failure instead of the first one and the
        /// errors it causes.
        public var continueOnError: Bool
        public var recordHistory: Bool
        /// Covers the statements that need approval; nil asks for each one.
        public var authorization: WriteAuthorization?
        /// Joins an open transaction and opens none, for a statement that
        /// needs no transaction but must not break the user's.
        var joinsOnly = false

        public init(
            opensTransaction: Bool = true, changesSchema: Bool = false, continueOnError: Bool = false,
            recordHistory: Bool = true, authorization: WriteAuthorization? = nil
        ) {
            self.opensTransaction = opensTransaction
            self.changesSchema = changesSchema
            self.continueOnError = continueOnError
            self.recordHistory = recordHistory
            self.authorization = authorization
        }
    }

    public struct Outcome<Value: Sendable>: Sendable {
        public let value: Value
        /// The statements were saved or undone together. False when the scope
        /// opened no transaction or a statement committed it on the way.
        public let isAtomic: Bool
        public let succeeded: Int
        /// How many of the statements that succeeded are still applied, in a
        /// joined transaction as long as the user does not roll it back.
        public let kept: Int
        public let failureCount: Int
        /// The first failures, at most `reportedFailures`: a script can hold
        /// millions of statements, and all of them can fail.
        public let failures: [StatementFailure]
    }

    public static let reportedFailures = 100

    /// Runs `body` and ends the transaction as it returns: `.commit` saves
    /// its statements and `.rollback` undoes them. An error `body` throws
    /// rolls back and is thrown again, and so does cancelling the caller.
    ///
    /// Inside a transaction that was already open, "saves" and "undoes" mean
    /// releasing the scope's savepoint and rolling back to it. Throws
    /// `OpenTransactionRefusal` before anything runs when that transaction
    /// cannot be joined, and `OpenTransactionLost` when an error ended it.
    ///
    /// Throws `TransactionRolledBackOnCommit` when `body` asks to commit
    /// after a statement failed without being undone. PostgreSQL rolls back
    /// at such a COMMIT (checked on a server by
    /// `PostgresScriptImportTests`), and the other engines would save the
    /// run without the failed statement, so every engine is rolled back
    /// alike. Inside a transaction that was already open the failure itself is
    /// thrown instead, since that transaction was not rolled back.
    public static func run<Value: Sendable>(
        on session: Session, options: Options = Options(), isolation: isolated (any Actor)? = #isolation,
        _ body: (TransactionScopeRunner) async throws -> (Value, End)
    ) async throws -> Outcome<Value> {
        let runner = TransactionScopeRunner(session: session, options: options)
        try await runner.open()
        let value: Value
        let end: End
        do {
            (value, end) = try await body(runner)
            // A cancelled caller's stream ends early without an error, so the
            // body can take half a script for the whole of it.
            if end == .commit { try Task.checkCancellation() }
        } catch {
            throw await runner.abandon(after: error)
        }
        try await runner.finish(end)
        return await runner.outcome(value)
    }

    /// Runs `statements` in order and stops at the first failure. Returns how
    /// many ran. The failure is thrown as it came when nothing stays applied,
    /// and as a `PartialApplyError` otherwise.
    ///
    /// `onSaved` gets the number of statements saved so far after each one
    /// that stands on its own. Inside a transaction it is not called: there
    /// nothing is saved before the COMMIT.
    ///
    /// `check` runs before the first statement and stops the run by throwing.
    /// It runs inside the scope because it may read from the same connection:
    /// on PostgreSQL a read that fails leaves an open transaction only able
    /// to roll back, unless a savepoint is there to return to.
    ///
    /// With `joinsOnly` the statements run inside a transaction that is
    /// already open, and otherwise each on its own.
    @discardableResult
    public static func run(
        _ statements: [String], on session: Session, changesSchema: Bool = false, joinsOnly: Bool = false,
        authorization: WriteAuthorization? = nil, check: (@Sendable () async throws -> Void)? = nil,
        onSaved: (@Sendable (Int) async -> Void)? = nil
    ) async throws -> Int {
        var options = Options(changesSchema: changesSchema, authorization: authorization)
        options.joinsOnly = joinsOnly
        let outcome = try await run(on: session, options: options) { runner -> ((any Error)?, End) in
            try await check?()
            for (index, sql) in statements.enumerated() {
                do {
                    try await runner.run(sql)
                } catch {
                    return (error, .rollback)
                }
                if let onSaved, await !runner.isAtomic { await onSaved(index + 1) }
            }
            return (nil, .commit)
        }
        guard let error = outcome.value else { return statements.count }
        guard outcome.kept > 0, let failure = outcome.failures.first else { throw error }
        func masked(_ sql: String) -> String {
            DangerGuard.classify(sql, driver: session.config.driver).first?.display ?? sql
        }
        throw PartialApplyError(
            applied: statements.prefix(outcome.kept).map(masked), failedStatement: masked(statements[failure.index]),
            notRun: statements.dropFirst(failure.index + 1).map(masked), total: statements.count, failedAt: failure,
            failedMayBeApplied: session.mayHaveApplied(failure.error)
        )
    }

    /// Runs one statement that needs no transaction, such as an EXPLAIN. When
    /// one is open it runs behind a savepoint, because on PostgreSQL an error
    /// leaves the whole transaction only able to roll back
    /// (https://www.postgresql.org/docs/current/tutorial-transactions.html).
    ///
    /// `events` ends once the savepoint is gone, and `run` once that is so for
    /// a reader that stopped early too, so the caller waits for it before it
    /// sends the next statement.
    public static func stream(
        _ sql: String, on session: Session, authorization: WriteAuthorization? = nil
    ) -> (events: AsyncThrowingStream<ResultEvent, Error>, run: Task<Void, Never>) {
        let (events, continuation) = AsyncThrowingStream<ResultEvent, Error>.makeStream()
        var options = Options(authorization: authorization)
        options.joinsOnly = true
        let work = Task { [options] in
            do {
                _ = try await run(on: session, options: options) { runner -> (Bool, End) in
                    try await runner.run(sql, line: nil) { continuation.yield($0) }
                    return (true, .commit)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { termination in
            if case .cancelled = termination { work.cancel() }
        }
        return (events, work)
    }
}

/// Runs the statements of one `TransactionScope`, which hands it to its body.
/// It must not be used after the body returns.
public actor TransactionScopeRunner {
    private enum Phase {
        /// The scope holds no transaction: each statement stands on its own.
        case alone
        case open
        /// A failure was not undone, so only a rollback is left.
        case rollbackOnly(any Error)
        /// A statement committed the transaction on its own, so the ones
        /// after it stand alone.
        case committedByServer
        case ended(committed: Bool)
    }

    /// One name for every statement: setting it again moves it on SQL Server,
    /// and the other engines release it before the next one.
    private static let savepoint = "berrydb_stmt"

    private let session: Session
    /// For the scope's own statements. They must run wherever a statement of
    /// the body has left the connection, or its transaction would stay open.
    private let ownSession: Session
    private let options: TransactionScope.Options
    private var phase = Phase.alone
    /// The savepoint the scope runs behind when a transaction was already
    /// open. That transaction is not the scope's to end.
    private var joinedAt: String?
    private var given = 0
    private var succeeded = 0
    private var failureCount = 0
    private var failures: [StatementFailure] = []

    private var transactions: TransactionDialect { session.dialect.transactions }
    private var tracker: SessionStateTracker { .shared }

    init(session: Session, options: TransactionScope.Options) {
        self.session = session
        self.ownSession = session.unbound
        self.options = options
    }

    /// Whether what ran so far can still be undone together.
    public var isAtomic: Bool {
        switch phase {
        case .alone, .committedByServer: false
        case .open, .rollbackOnly, .ended: true
        }
    }

    /// Runs one statement. `line` is where it starts in the script it comes
    /// from, for the failure it may end in. With `continueOnError` a failed
    /// statement is undone and its failure returned; otherwise, and when the
    /// run cannot go on, the failure is thrown.
    @discardableResult
    public func run(_ sql: String, line: Int? = nil) async throws -> StatementFailure? {
        try await run(sql, line: line, onEvent: { _ in })
    }

    /// As `run(_:line:)`, handing on each event of the statement's result.
    @discardableResult
    func run(
        _ sql: String, line: Int?, onEvent: @Sendable (ResultEvent) -> Void
    ) async throws -> StatementFailure? {
        let index = given
        given += 1
        switch phase {
        case .alone, .committedByServer:
            do {
                try await send(sql, onEvent: onEvent)
            } catch {
                return try report(StatementFailure(index: index, line: line, error: error))
            }
            succeeded += 1
            return nil
        case .open:
            return try await runInTransaction(sql, index: index, line: line, onEvent: onEvent)
        case .rollbackOnly(let error):
            throw error
        case .ended:
            preconditionFailure("A transaction scope's runner was used after the scope ended.")
        }
    }

    // MARK: Opening and ending

    func open() async throws {
        guard options.opensTransaction, session.supportsTransactions, let begin = transactions.begin else { return }
        try Task.checkCancellation()
        let savepoint = "berrydb_apply_\(tracker.nextSavepointNumber(for: session.id))"
        let found = try await openTransaction(probedWith: savepoint)
        if found != .none {
            guard try await joinsOpenTransaction() else { return }
            if found == .open, let set = transactions.savepoint(savepoint) { try await sendOwn(set) }
            joinedAt = savepoint
            tracker.setTransactionJoined(true, sessionID: session.id)
            phase = .open
            return
        }
        guard !options.joinsOnly, !(options.changesSchema && transactions.ddl == .implicitCommit) else { return }
        let origin = tracker.openTransactionOrigin(for: session.id)
        tracker.setTransactionOrigin(.scope, sessionID: session.id)
        do {
            try await sendOwn(begin, recordHistory: options.recordHistory)
        } catch {
            // PostgreSQL refuses BEGIN in a failed transaction, which is
            // still the user's to roll back.
            tracker.setTransactionOrigin(origin ?? .statement, sessionID: session.id)
            throw error
        }
        phase = .open
    }

    private enum OpenTransaction {
        case none
        case open
        /// Open, with the savepoint the server was asked with still set.
        case openBehindSavepoint
    }

    /// Whether the connection holds a transaction, from the server: what it
    /// reports, or else what it makes of a savepoint. The statements sent so
    /// far do not tell, since an error, a failed script or a schema change
    /// opens or ends a transaction without a keyword saying so.
    private func openTransaction(probedWith savepoint: String) async throws -> OpenTransaction {
        switch await session.serverTransactionState() {
        case .open:
            return .open
        case .none:
            tracker.recordServerTransactionState(.none, sessionID: session.id)
            return .none
        case .unknown:
            break
        }
        guard let set = transactions.savepoint(savepoint) else { return .none }
        switch transactions.savepointOutsideTransaction {
        case .unavailable:
            return .none
        case .refused:
            do {
                try await sendOwn(set)
            } catch DriverError.queryFailed {
                // A PostgreSQL transaction that already failed refuses the
                // savepoint too, and then also the BEGIN sent next, so that
                // error reaches the caller and nothing runs.
                return .none
            }
            tracker.recordServerTransactionState(.open, sessionID: session.id)
            return .openBehindSavepoint
        case .forgotten:
            guard let release = transactions.releaseSavepoint(savepoint) else { return .none }
            try await sendOwn(set)
            do {
                try await sendOwn(release)
            } catch DriverError.queryFailed {
                tracker.recordServerTransactionState(.none, sessionID: session.id)
                return .none
            }
            tracker.recordServerTransactionState(.open, sessionID: session.id)
            return .open
        case .opensTransaction:
            // Asking would open one. The statements decide, and a BEGIN they
            // are wrong about is refused inside a transaction
            // (https://www.sqlite.org/lang_transaction.html).
            return tracker.openTransactionOrigin(for: session.id) == nil ? .none : .open
        }
    }

    /// False when the scope runs its statements as if no transaction were
    /// open, which only one that opens none may do. Throws when it must not
    /// run at all.
    private func joinsOpenTransaction() async throws -> Bool {
        let commitsAtSchemaChange = options.changesSchema && transactions.ddl == .implicitCommit
        // MySQL answers the probe with whether a transaction is open, not
        // with whose it is, and says nothing when a later statement ends it.
        // Only the app's own is known to be one the user is deciding on. With
        // autocommit off every statement waits for a COMMIT anyway.
        let isKnown = transactions.savepointOutsideTransaction != .forgotten
            || tracker.openTransactionOrigin(for: session.id) == .manual
        guard !isKnown || commitsAtSchemaChange else { return true }
        let isAutocommitOff = await isAutocommitOff()
        if !isKnown, !isAutocommitOff {
            if options.joinsOnly, !commitsAtSchemaChange { return false }
            throw OpenTransactionRefusal.openedElsewhere
        }
        if commitsAtSchemaChange {
            throw isAutocommitOff ? OpenTransactionRefusal.schemaChangeWithoutAutocommit : .schemaChange
        }
        return true
    }

    /// Then the engine opens the next transaction as soon as one ends, so
    /// telling the user to end it first would not help.
    private func isAutocommitOff() async -> Bool {
        await number(transactions.autocommitQuery) == 0
    }

    func finish(_ end: TransactionScope.End) async throws {
        if let joinedAt {
            defer { tracker.setTransactionJoined(false, sessionID: session.id) }
            return try await leaveOpenTransaction(end, savepoint: joinedAt)
        }
        defer { tracker.endScopeOrigin(sessionID: session.id) }
        switch (phase, end) {
        case (.alone, _), (.committedByServer, .rollback), (.ended, _):
            return
        case (.committedByServer, .commit):
            // A procedure the script called can have turned autocommit off.
            // MySQL then opens a transaction of its own for the statements
            // after the one that committed
            // (https://dev.mysql.com/doc/refman/8.4/en/commit.html), and only
            // a COMMIT saves them. With autocommit on nothing is open and the
            // COMMIT is accepted (checked on a server by
            // `MySQLTransactionScopeTests`).
            guard let commit = transactions.commit else { return }
            try await sendOwn(commit, recordHistory: options.recordHistory)
        case (.rollbackOnly(let cause), .commit):
            await rollBack()
            throw TransactionRolledBackOnCommit(cause: cause)
        case (.rollbackOnly, .rollback):
            // The failure is what the caller reports; one more from the
            // rollback adds nothing to it.
            await rollBack()
        case (.open, .rollback):
            if let error = await rollBack() { throw error }
        case (.open, .commit):
            guard let commit = transactions.commit else { return }
            do {
                try await sendOwn(commit, recordHistory: options.recordHistory)
            } catch DriverError.commitRolledBack {
                phase = .ended(committed: false)
                throw DriverError.commitRolledBack
            } catch {
                // A refused COMMIT leaves SQLite's transaction open
                // (https://www.sqlite.org/lang_transaction.html).
                await rollBack()
                throw error
            }
            phase = .ended(committed: true)
        }
    }

    /// Undoes what is still open after the body threw `error`, and returns
    /// what the caller is told.
    func abandon(after error: any Error) async -> any Error {
        if let joinedAt {
            defer { tracker.setTransactionJoined(false, sessionID: session.id) }
            do {
                try await undoInOpenTransaction(savepoint: joinedAt, after: error)
                return error
            } catch {
                return error
            }
        }
        defer { tracker.endScopeOrigin(sessionID: session.id) }
        switch phase {
        case .alone, .committedByServer, .ended: break
        case .open, .rollbackOnly: await rollBack()
        }
        return error
    }

    // MARK: Inside a transaction that was already open

    /// Ends the scope and leaves the transaction it joined open.
    private func leaveOpenTransaction(_ end: TransactionScope.End, savepoint: String) async throws {
        switch (phase, end) {
        case (.open, .commit):
            if let release = transactions.releaseSavepoint(savepoint) {
                do {
                    try await sendOwn(release)
                } catch {
                    try await undoInOpenTransaction(savepoint: savepoint, after: error)
                    throw error
                }
            }
            phase = .ended(committed: true)
        case (.open, .rollback):
            try await undoInOpenTransaction(savepoint: savepoint, after: nil)
        case (.rollbackOnly(let cause), .rollback):
            try await undoInOpenTransaction(savepoint: savepoint, after: cause)
        case (.rollbackOnly(let cause), .commit):
            try await undoInOpenTransaction(savepoint: savepoint, after: cause)
            throw cause
        case (.alone, _), (.committedByServer, _), (.ended, _):
            return
        }
    }

    /// Undoes the scope's statements and nothing before them. Throws
    /// `OpenTransactionLost` when `cause`, or the undoing itself, took the
    /// whole transaction with it.
    private func undoInOpenTransaction(savepoint: String, after cause: (any Error)?) async throws {
        phase = .ended(committed: false)
        let reported = (cause as? TransactionEndedByServer)?.cause ?? cause
        if reported?.isLostConnection == true {
            // The transaction went with the connection, and the caller
            // reports that.
            await recordLostTransaction()
            return
        }
        if let reported, let state = await number(transactions.stateQuery), state != 1 {
            // Only a full rollback is left, and the server may have done it.
            if state != 0, let rollback = transactions.rollback {
                try await sendOwn(rollback, recordHistory: options.recordHistory)
            }
            await recordLostTransaction()
            tracker.announceUndone(sessionID: session.id)
            throw OpenTransactionLost(cause: reported)
        }
        guard let undo = transactions.rollbackToSavepoint(savepoint) else { return }
        do {
            try await sendOwn(undo)
            if let release = transactions.releaseSavepoint(savepoint) { try await sendOwn(release) }
        } catch {
            guard await recordLostTransaction(), !error.isLostConnection else { throw error }
            tracker.announceUndone(sessionID: session.id)
            throw OpenTransactionLost(cause: reported ?? error)
        }
    }

    /// Records that the open transaction is gone, unless the server says that
    /// it is not, and returns whether it is.
    @discardableResult
    private func recordLostTransaction() async -> Bool {
        guard await session.serverTransactionState() != .open else { return false }
        tracker.recordServerTransactionState(.none, sessionID: session.id)
        return true
    }

    func outcome<Value: Sendable>(_ value: Value) -> TransactionScope.Outcome<Value> {
        let kept = switch phase {
        case .ended(committed: false): 0
        case .alone, .committedByServer, .ended, .open, .rollbackOnly: succeeded
        }
        return TransactionScope.Outcome(
            value: value, isAtomic: isAtomic, succeeded: succeeded, kept: kept, failureCount: failureCount,
            failures: failures
        )
    }

    /// Returns the error of a ROLLBACK that failed.
    @discardableResult
    private func rollBack() async -> (any Error)? {
        guard let rollback = transactions.rollback else { return nil }
        let failed = if case .rollbackOnly = phase { true } else { false }
        phase = .ended(committed: false)
        // SQL Server can have ended the transaction with the error, and then
        // refuses ROLLBACK with error 3903
        // (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-3000-to-3999).
        if failed, await number(transactions.stateQuery) == 0 {
            tracker.recordServerTransactionState(.none, sessionID: session.id)
            return nil
        }
        do {
            try await sendOwn(rollback, recordHistory: options.recordHistory)
            return nil
        } catch {
            // A transaction ROLLBACK cannot end is gone, unless the server
            // says otherwise. The tracker still has the one BEGIN opened, and
            // would keep reads off the other connections for it.
            await recordLostTransaction()
            return error
        }
    }

    // MARK: Statements inside the transaction

    private func runInTransaction(
        _ sql: String, index: Int, line: Int?, onEvent: @Sendable (ResultEvent) -> Void
    ) async throws -> StatementFailure? {
        let refusal: (any Error)? = if controlsTransaction(sql) {
            TransactionControlRefused(line: line)
        } else if joinedAt != nil, transactions.mayCommitImplicitly(sql) {
            // It would save what the user has not decided on yet.
            await isAutocommitOff()
                ? OpenTransactionRefusal.statementMayCommitWithoutAutocommit(line: line) : .statementMayCommit(line: line)
        } else {
            nil
        }
        if let refusal {
            // Not sent, so there is nothing to undo.
            if !options.continueOnError { phase = .rollbackOnly(refusal) }
            return try report(StatementFailure(index: index, line: line, error: refusal))
        }
        // A savepoint also tells whether a statement committed the
        // transaction: committing removes every savepoint
        // (https://dev.mysql.com/doc/refman/8.4/en/savepoint.html).
        let mayCommit = transactions.mayCommitImplicitly(sql)
        guard options.continueOnError || mayCommit else {
            do {
                try await send(sql, onEvent: onEvent)
            } catch {
                phase = .rollbackOnly(error)
                return try report(StatementFailure(index: index, line: line, error: error))
            }
            succeeded += 1
            return nil
        }

        if let savepoint = transactions.savepoint(Self.savepoint) {
            try await sendInTransaction(savepoint)
        }
        do {
            try await send(sql, onEvent: onEvent)
        } catch {
            return try await undo(StatementFailure(index: index, line: line, error: error), mayCommit: mayCommit)
        }
        succeeded += 1
        if let release = transactions.releaseSavepoint(Self.savepoint) {
            do {
                try await sendOwn(release)
            } catch DriverError.queryFailed where mayCommit {
                leaveCommittedTransaction()
            } catch {
                phase = .rollbackOnly(error)
                throw error
            }
        }
        return nil
    }

    /// Undoes the statement that failed and leaves the ones before it.
    private func undo(_ failure: StatementFailure, mayCommit: Bool) async throws -> StatementFailure {
        switch failure.error {
        case let error where error.isLostConnection:
            // The transaction went with the connection; a statement sent now
            // could run on a new one, outside any transaction.
            phase = .rollbackOnly(failure.error)
            count(failure)
            throw failure.error
        default:
            break
        }
        guard try await rollBackToSavepoint() else {
            if mayCommit {
                // MariaDB commits even when the statement then fails
                // (https://mariadb.com/kb/en/sql-statements-that-cause-an-implicit-commit/).
                leaveCommittedTransaction()
                return try report(failure)
            }
            let ended = TransactionEndedByServer(cause: failure.error)
            phase = .rollbackOnly(ended)
            count(failure)
            throw ended
        }
        if !options.continueOnError { phase = .rollbackOnly(failure.error) }
        return try report(failure)
    }

    /// False when the savepoint is gone or the transaction can no longer use
    /// one. Throws when that cannot be told.
    private func rollBackToSavepoint() async throws -> Bool {
        if let state = await number(transactions.stateQuery), state != 1 { return false }
        guard let undo = transactions.rollbackToSavepoint(Self.savepoint) else { return false }
        do {
            try await sendOwn(undo)
        } catch DriverError.queryFailed {
            return false
        } catch {
            phase = .rollbackOnly(error)
            throw error
        }
        // Rolling back to a savepoint keeps it set
        // (https://www.postgresql.org/docs/current/sql-rollback-to.html), so
        // each failure would leave one more behind.
        if let release = transactions.releaseSavepoint(Self.savepoint) { try await sendInTransaction(release) }
        return true
    }

    private func leaveCommittedTransaction() {
        phase = .committedByServer
        // The tracker reads keywords, and none of them said COMMIT.
        tracker.recordServerTransactionState(.none, sessionID: session.id)
    }

    /// One T-SQL text can hold several statements without a separator, which
    /// the dialect's look at the first words does not see.
    private func controlsTransaction(_ sql: String) -> Bool {
        if transactions.isTransactionControl(sql) { return true }
        guard transactions.runsUnseparatedStatements else { return false }
        return DangerGuard.classify(sql, driver: session.config.driver).contains { $0.effect == .transactionControl }
    }

    // MARK: Failures

    private func count(_ failure: StatementFailure) {
        failureCount += 1
        if failures.count < TransactionScope.reportedFailures { failures.append(failure) }
    }

    /// Counts `failure`, then returns it when the run goes on past it and
    /// throws its error otherwise. A cancelled run never goes on.
    private func report(_ failure: StatementFailure) throws -> StatementFailure {
        count(failure)
        guard options.continueOnError, !failure.error.isCancellation else { throw failure.error }
        return failure
    }

    // MARK: Sending

    private func send(_ sql: String, onEvent: @Sendable (ResultEvent) -> Void) async throws {
        let events = QueryService.execute(
            sql, on: session, autoLimit: nil, recordHistory: options.recordHistory, authorization: options.authorization
        )
        for try await event in events { onEvent(event) }
        // The stream of a cancelled task ends without an error, whether or
        // not the statement ran.
        try Task.checkCancellation()
    }

    private func sendInTransaction(_ sql: String) async throws {
        do {
            try await sendOwn(sql)
        } catch {
            phase = .rollbackOnly(error)
            throw error
        }
    }

    /// Sends a statement of the scope's own in a task that the caller's
    /// cancellation does not reach. `QueryService` stops a statement whose
    /// caller is cancelled, which for a ROLLBACK would leave the transaction
    /// open on the session's connection. Only the statements that open and
    /// end the transaction go to history; savepoints are not the user's.
    private func sendOwn(_ sql: String, recordHistory: Bool = false) async throws {
        let session = ownSession
        try await Task {
            for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: recordHistory) {}
        }.value
    }

    /// The number a query of the dialect answers, or nil when the engine has
    /// no such query or it gave none.
    private func number(_ query: String?) async -> Int64? {
        guard let query else { return nil }
        let session = ownSession
        return await Task { () -> Int64? in
            var number: Int64?
            do {
                for try await event in QueryService.execute(query, on: session, autoLimit: nil, recordHistory: false) {
                    if case .rows(let rows) = event, case .int(let value)? = rows.first?.first { number = value }
                }
            } catch {
                return nil
            }
            return number
        }.value
    }
}

extension Error {
    /// The user or the caller stopped the statement, so the server did not
    /// refuse it.
    var isCancellation: Bool {
        if case DriverError.cancelled? = self as? DriverError { return true }
        return self is CancellationError
    }

    /// The connection is gone, and with it any transaction it held.
    var isLostConnection: Bool {
        switch self as? DriverError {
        case .connectionLost, .notConnected: true
        default: false
        }
    }
}
