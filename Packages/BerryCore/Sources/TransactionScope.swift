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
}

/// Runs statements as one transaction and is the only place that sends the
/// statements opening and ending it for the grid, the designers and the
/// imports. `TransactionController`, whose transaction outlives a call, takes
/// the same statements from the dialect.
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
        /// Opens a transaction around the run where the engine has them.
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
        /// How many of the statements that succeeded are still applied.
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
    /// Throws `TransactionRolledBackOnCommit` when `body` asks to commit
    /// after a statement failed without being undone. PostgreSQL answers
    /// such a COMMIT with a rollback and no error (checked on a server by
    /// `PostgresScriptImportTests`), and the other engines would save the
    /// run without the failed statement, so every engine is rolled back
    /// alike.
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
            await runner.abandon()
            throw error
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
    @discardableResult
    public static func run(
        _ statements: [String], on session: Session, changesSchema: Bool = false,
        authorization: WriteAuthorization? = nil, onSaved: (@Sendable (Int) async -> Void)? = nil
    ) async throws -> Int {
        let options = Options(changesSchema: changesSchema, authorization: authorization)
        let outcome = try await run(on: session, options: options) { runner -> ((any Error)?, End) in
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
    private let options: TransactionScope.Options
    private var phase = Phase.alone
    private var given = 0
    private var succeeded = 0
    private var failureCount = 0
    private var failures: [StatementFailure] = []

    private var transactions: TransactionDialect { session.dialect.transactions }

    init(session: Session, options: TransactionScope.Options) {
        self.session = session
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
        let index = given
        given += 1
        switch phase {
        case .alone, .committedByServer:
            do {
                try await send(sql)
            } catch {
                return try report(StatementFailure(index: index, line: line, error: error))
            }
            succeeded += 1
            return nil
        case .open:
            return try await runInTransaction(sql, index: index, line: line)
        case .rollbackOnly(let error):
            throw error
        case .ended:
            preconditionFailure("A transaction scope's runner was used after the scope ended.")
        }
    }

    // MARK: Opening and ending

    func open() async throws {
        guard options.opensTransaction, session.supportsTransactions, let begin = transactions.begin,
              !(options.changesSchema && transactions.ddl == .implicitCommit)
        else { return }
        try Task.checkCancellation()
        try await sendOwn(begin, recordHistory: options.recordHistory)
        phase = .open
    }

    func finish(_ end: TransactionScope.End) async throws {
        switch (phase, end) {
        case (.alone, _), (.committedByServer, .rollback), (.ended, _):
            return
        case (.committedByServer, .commit):
            // On a session with autocommit off MySQL opens a transaction of
            // its own for the statements after the one that committed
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
            } catch {
                // A refused COMMIT leaves SQLite's transaction open
                // (https://www.sqlite.org/lang_transaction.html).
                await rollBack()
                throw error
            }
            phase = .ended(committed: true)
        }
    }

    /// Rolls back what is still open after the body threw.
    func abandon() async {
        switch phase {
        case .alone, .committedByServer, .ended: return
        case .open, .rollbackOnly: await rollBack()
        }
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
        if failed, await transactionState() == 0 {
            SessionStateTracker.shared.recordServerTransactionState(.none, sessionID: session.id)
            return nil
        }
        do {
            try await sendOwn(rollback, recordHistory: options.recordHistory)
            return nil
        } catch {
            // A transaction ROLLBACK cannot end is gone, unless the server
            // says otherwise. The tracker still has the one BEGIN opened, and
            // would keep reads off the other connections for it.
            if await session.serverTransactionState() != .open {
                SessionStateTracker.shared.recordServerTransactionState(.none, sessionID: session.id)
            }
            return error
        }
    }

    // MARK: Statements inside the transaction

    private func runInTransaction(_ sql: String, index: Int, line: Int?) async throws -> StatementFailure? {
        if controlsTransaction(sql) {
            // Not sent, so there is nothing to undo.
            let refusal = TransactionControlRefused(line: line)
            if !options.continueOnError { phase = .rollbackOnly(refusal) }
            return try report(StatementFailure(index: index, line: line, error: refusal))
        }
        // A savepoint also tells whether a statement committed the
        // transaction: committing removes every savepoint
        // (https://dev.mysql.com/doc/refman/8.4/en/savepoint.html).
        let mayCommit = transactions.mayCommitImplicitly(sql)
        guard options.continueOnError || mayCommit else {
            do {
                try await send(sql)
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
            try await send(sql)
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
        case DriverError.connectionLost, DriverError.notConnected:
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
        if let state = await transactionState(), state != 1 { return false }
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
        SessionStateTracker.shared.recordServerTransactionState(.none, sessionID: session.id)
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

    private func send(_ sql: String) async throws {
        let events = QueryService.execute(
            sql, on: session, autoLimit: nil, recordHistory: options.recordHistory, authorization: options.authorization
        )
        for try await _ in events {}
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
        let session = session
        try await Task {
            for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: recordHistory) {}
        }.value
    }

    /// What `TransactionDialect.stateQuery` answers, or nil when the engine
    /// has no such query or it gave no number.
    private func transactionState() async -> Int64? {
        guard let query = transactions.stateQuery else { return nil }
        let session = session
        return await Task { () -> Int64? in
            var state: Int64?
            do {
                for try await event in QueryService.execute(query, on: session, autoLimit: nil, recordHistory: false) {
                    if case .rows(let rows) = event, case .int(let value)? = rows.first?.first { state = value }
                }
            } catch {
                return nil
            }
            return state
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
}
