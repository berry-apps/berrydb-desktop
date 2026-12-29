import BerryDriverKit
import Foundation
import Observation

/// Manual transaction control for the SQL editor.
///
/// State is connection-scoped: the workspace shares one physical connection,
/// so a transaction opened here spans every editor tab on that session. When
/// `autoCommit` is off, the editor calls `beginIfNeeded` before running, and
/// the user ends the transaction with Commit or Rollback. The statements are
/// the session dialect's and go through the single SQL path, so history still
/// records them. On an engine without transactions nothing is opened.
///
/// What the app applies while a transaction is open, such as grid edits,
/// joins it through `TransactionScope` and stays undecided until the user
/// commits or rolls back here.
@MainActor
@Observable
public final class TransactionController {
    /// The connection holds a transaction that is the user's to end, whether
    /// this controller opened it or a statement typed in the editor did. One
    /// that a `TransactionScope` opened for a run of its own is not: it ends
    /// with that run.
    ///
    /// Read from `SessionStateTracker` rather than kept here, because a
    /// statement or an error can end the transaction without this controller.
    public var isActive: Bool {
        // `changes` makes a view that reads this update with the tracker,
        // which is not observable.
        _ = changes
        guard let sessionID, let origin = tracker.openTransactionOrigin(for: sessionID) else { return false }
        return origin != .scope
    }
    /// When false, the editor opens a transaction before the next run and
    /// holds it until the user commits or rolls back.
    public var autoCommit = true
    /// Last BEGIN/COMMIT/ROLLBACK failure, surfaced by the editor toolbar. It
    /// goes once a statement typed in the editor opens or ends a transaction
    /// after it, since it would read as being about that one.
    public private(set) var lastError: String?
    /// `isActive` as the failure in `lastError` left it.
    @ObservationIgnored private var wasActiveAtFailure = false

    /// A grid apply, a designer or an import runs inside the open transaction
    /// now, so it must not be ended until that is done.
    public var isInUse: Bool {
        _ = changes
        return sessionID.map(tracker.isTransactionJoined(for:)) ?? false
    }

    /// Called once what the user's transaction had changed is undone, all of
    /// it or what came after a savepoint, for what still shows it: before
    /// `rollback` returns, after a ROLLBACK typed in the editor, and after the
    /// server undid it on its own, whichever statement it answered that way.
    /// It can be called more than once for one transaction.
    @ObservationIgnored public var onRollback: (() -> Void)?

    /// Called when a transaction that is the user's to end has opened, or has
    /// changed while open.
    @ObservationIgnored public var onOpen: (() -> Void)?

    /// Called when no transaction of the user's is open any more, whether it
    /// was committed or undone. It can be called more than once for one
    /// transaction, and also after a run that had one of its own.
    @ObservationIgnored public var onEnd: (() -> Void)?

    private var sessionID: UUID?
    private var changes = 0
    @ObservationIgnored private var observation: SessionStateTracker.Observation?
    private var tracker: SessionStateTracker { .shared }

    /// `session` is the one whose transaction `isActive` describes; without
    /// it, the one of the first call.
    public init(session: Session? = nil) {
        if let session { follow(session) }
    }

    private func follow(_ session: Session) {
        guard sessionID != session.id else { return }
        sessionID = session.id
        observation = tracker.observe(sessionID: session.id) { [weak self] change in
            Task { @MainActor in
                switch change {
                case .transaction: self?.transactionChanged()
                case .undone: self?.onRollback?()
                }
            }
        }
    }

    /// The change that a failed statement made itself can arrive after its
    /// failure is in `lastError`, so only a state other than the one it left
    /// takes the failure away.
    ///
    /// A COMMIT without an answer went with its connection, so its transaction
    /// is no longer open. That says nothing about what became of it, and only
    /// the next transaction takes the message away.
    private func transactionChanged() {
        changes += 1
        if isActive { onOpen?() } else { onEnd?() }
        guard let lastError, isActive != wasActiveAtFailure else { return }
        if !isActive, lastError == DriverError.writeOutcomeUnknown.localizedDescription {
            wasActiveAtFailure = false
        } else {
            self.lastError = nil
        }
    }

    /// Opens a transaction if manual mode is on and none is open yet.
    /// Returns true when it is safe to proceed with the run.
    ///
    /// Two editors can wait here for the same scope, so whether a transaction
    /// is open is read once this has the connection: a second BEGIN would
    /// commit the first editor's work on MySQL
    /// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html).
    @discardableResult
    public func beginIfNeeded(session: Session) async -> Bool {
        // Without transactions each statement stands on its own whatever the
        // mode, so there is nothing to open before the run.
        guard !autoCommit, session.supportsTransactions else { return true }
        follow(session)
        return await alone(on: session) { await self.beginUnlessOpen(session: session) }
    }

    private func beginUnlessOpen(session: Session) async -> Bool {
        if isActive {
            // An earlier run can have ended the transaction on the server,
            // through an error or a COMMIT typed in the editor; without a
            // new BEGIN this run's statements would each commit on their own
            // while Rollback is still offered. Only a reported `.none` opens
            // a new one: with `.unknown` a BEGIN could land inside a
            // transaction that is still open, which MySQL answers by
            // committing it
            // (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html).
            guard await session.serverTransactionState() == .none else { return true }
            tracker.recordServerTransactionState(.none, sessionID: session.id)
        }
        return await begin(session: session)
    }

    /// Returns false when no transaction was opened, with the reason in
    /// `lastError`.
    @discardableResult
    public func begin(session: Session) async -> Bool {
        follow(session)
        // A scope must not start before the transaction is marked as the
        // user's.
        return await alone(on: session) {
            guard await self.run(\.begin, session: session) == .complete else { return false }
            if self.isActive { self.tracker.setTransactionOrigin(.manual, sessionID: session.id) }
            return true
        }
    }

    /// Refused while a scope runs or waits: a user who presses Commit cannot
    /// know yet what it will have changed, and COMMIT would take away the
    /// savepoint it runs behind.
    ///
    /// Returns false when COMMIT failed or the server rolled the transaction
    /// back instead (`DriverError.commitRolledBack`). `lastError` keeps the
    /// failure even when the server reports that the transaction already
    /// ended, since its work may have been rolled back rather than committed.
    @discardableResult
    public func commit(session: Session) async -> Bool {
        follow(session)
        guard isActive else { return true }
        // After a refused COMMIT the tracker holds what the server said when
        // it was asked. Where it cannot tell, the transaction stays: a COMMIT
        // can fail and leave it open to be retried, as SQLite's does with
        // SQLITE_BUSY (https://www.sqlite.org/lang_transaction.html).
        // Rollback then ends one the server dropped.
        return await alone(on: session, refusingBehindChanges: true) {
            // It can have ended while this waited.
            guard self.isActive else { return true }
            return await self.run(\.commit, session: session) == .complete
        }
    }

    /// Refused while a scope runs or waits, as `commit` is.
    ///
    /// Returns false when ROLLBACK failed, with the failure in `lastError`,
    /// even when the transaction is taken as ended.
    @discardableResult
    public func rollback(session: Session) async -> Bool {
        follow(session)
        guard isActive else { return true }
        let rolledBack = await alone(on: session, refusingBehindChanges: true) {
            await self.rollBackOpenTransaction(session: session)
        }
        if rolledBack { onRollback?() }
        return rolledBack
    }

    private func rollBackOpenTransaction(session: Session) async -> Bool {
        // It can have ended while this waited, and a ROLLBACK without a
        // transaction fails on SQLite and SQL Server.
        guard isActive else { return true }
        let end = await run(\.rollback, session: session)
        guard end == .complete else {
            // A server that tells its state has already corrected the
            // tracker. SQL Server reaches this once an error aborted the
            // transaction on its own: it then refuses ROLLBACK with error
            // 3903
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql,
            // https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-3000-to-3999).
            //
            // Where it cannot tell it is taken as ended: a transaction that
            // ROLLBACK cannot end cannot be ended at all, so keeping it
            // would leave Commit and Rollback failing with no way out, and a
            // read on another connection held back for it. One that was only
            // stopped can be asked for again.
            guard end != .cancelled, isActive, await session.serverTransactionState() == .unknown,
                  await session.probedTransactionState() == .unknown
            else { return false }
            tracker.recordServerTransactionState(.none, sessionID: session.id, afterFailure: true)
            wasActiveAtFailure = false
            return false
        }
        return true
    }

    /// Runs `body` with the connection to itself. False, with the reason in
    /// `lastError`, when it did not get it.
    private func alone(
        on session: Session, refusingBehindChanges: Bool = false, _ body: () async -> Bool
    ) async -> Bool {
        do {
            return try await session.alone(for: .transactionControl, refusingBehindChanges: refusingBehindChanges, body)
        } catch {
            lastError = error.localizedDescription
            wasActiveAtFailure = isActive
            return false
        }
    }

    /// Turning auto-commit back ON while a transaction is open commits it,
    /// matching what every SQL client does on mode switch.
    public func setAutoCommit(_ on: Bool, session: Session) async {
        autoCommit = on
        // A failure from the other mode is stale, and with auto-commit on no
        // later BEGIN, COMMIT or ROLLBACK runs that would clear it.
        lastError = nil
        follow(session)
        if on, isActive {
            _ = await commit(session: session)
        }
    }

    /// How the statement ended, with the reason in `lastError` unless that is
    /// `.complete`.
    private func run(
        _ statement: KeyPath<TransactionDialect, String?>, session: Session
    ) async -> ResultBuffer.State {
        guard session.supportsTransactions, let sql = session.dialect.transactions[keyPath: statement] else {
            let message = DriverError.unsupported("\(session.driverDisplayName) has no transactions").localizedDescription
            lastError = message
            wasActiveAtFailure = isActive
            return .failed(message)
        }
        let buffer = ResultBuffer()
        buffer.consume(QueryService.execute(sql, on: session, autoLimit: nil))
        await buffer.waitUntilFinished()
        switch buffer.state {
        case .failed(let message): lastError = message
        // Stopped on the server, so it opened or ended nothing.
        case .cancelled: lastError = DriverError.cancelled.localizedDescription
        case .running, .complete: lastError = nil
        }
        if lastError != nil { wasActiveAtFailure = isActive }
        return buffer.state
    }
}
