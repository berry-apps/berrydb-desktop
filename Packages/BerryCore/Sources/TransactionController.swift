import BerryDriverKit
import Foundation
import Observation

/// Manual transaction control for the SQL editor.
///
/// State is connection-scoped: the workspace shares one physical connection,
/// so a transaction opened here spans every editor tab on that session. When
/// `autoCommit` is off, the editor calls `beginIfNeeded` before running, and
/// the user ends the transaction with Commit or Rollback. BEGIN/COMMIT/ROLLBACK
/// go through the single SQL path, so history still records them.
///
/// Scope note: the grid's inline-edit apply wraps its own transaction and
/// is meant to be used with autoCommit on; nesting is not attempted here.
@MainActor
@Observable
public final class TransactionController {
    /// A manual transaction is currently open on the connection.
    public private(set) var isActive = false
    /// When false, the editor opens a transaction before the next run and
    /// holds it until the user commits or rolls back.
    public var autoCommit = true
    /// Last BEGIN/COMMIT/ROLLBACK failure, surfaced by the editor toolbar.
    public private(set) var lastError: String?

    public init() {}

    /// Opens a transaction if manual mode is on and none is open yet.
    /// Returns true when it is safe to proceed with the run.
    @discardableResult
    public func beginIfNeeded(session: Session) async -> Bool {
        guard !autoCommit else { return true }
        if isActive {
            // An earlier run can have ended the transaction on the server,
            // through an error or a COMMIT typed in the editor; without a
            // new BEGIN this run's statements would each commit on their own
            // while Rollback is still offered. Only a reported `.none` opens
            // a new one: with `.unknown` a BEGIN could land inside a
            // transaction that is still open, which MySQL answers by
            // committing it
            // (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html).
            guard await serverTransactionState(of: session) == .none else { return true }
            isActive = false
        }
        return await run(session.dialect.beginTransactionSQL(), session: session, activeAfter: true)
    }

    @discardableResult
    public func begin(session: Session) async -> Bool {
        await run(session.dialect.beginTransactionSQL(), session: session, activeAfter: true)
    }

    /// Returns false when COMMIT failed. `lastError` keeps the failure even
    /// when the server reports that the transaction already ended, since its
    /// work may have been rolled back rather than committed.
    @discardableResult
    public func commit(session: Session) async -> Bool {
        guard isActive else { return true }
        guard await run("COMMIT", session: session, activeAfter: false) else {
            // Without a report the transaction stays: a COMMIT can fail and
            // leave it open to be retried, as SQLite's does with SQLITE_BUSY
            // (https://www.sqlite.org/lang_transaction.html). Rollback then
            // ends one the server dropped.
            if await serverTransactionState(of: session) == .none { isActive = false }
            return false
        }
        return true
    }

    /// Returns false when ROLLBACK failed, with the failure in `lastError`,
    /// even when the transaction is taken as ended.
    @discardableResult
    public func rollback(session: Session) async -> Bool {
        guard isActive else { return true }
        guard await run("ROLLBACK", session: session, activeAfter: false) else {
            switch await serverTransactionState(of: session) {
            case .open:
                break
            case .none:
                isActive = false
            case .unknown:
                // Taken as ended: a transaction that ROLLBACK cannot end
                // cannot be ended at all, so keeping it would leave Commit
                // and Rollback failing with no way out. SQL Server reaches
                // this once an error aborted the transaction on its own: it
                // then refuses ROLLBACK with error 3903
                // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql,
                // https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-3000-to-3999).
                // The tracker still has the open transaction its BEGIN
                // recorded, so it is cleared too, or a read on another
                // connection would stay held back for it.
                isActive = false
                SessionStateTracker.shared.recordServerTransactionState(.none, sessionID: session.id)
            }
            return false
        }
        return true
    }

    /// Turning auto-commit back ON while a transaction is open commits it,
    /// matching what every SQL client does on mode switch.
    public func setAutoCommit(_ on: Bool, session: Session) async {
        autoCommit = on
        // A failure from the other mode is stale, and with auto-commit on no
        // later BEGIN, COMMIT or ROLLBACK runs that would clear it.
        lastError = nil
        if on, isActive {
            _ = await commit(session: session)
        }
    }

    private func run(_ sql: String, session: Session, activeAfter: Bool) async -> Bool {
        let buffer = ResultBuffer()
        buffer.consume(QueryService.execute(sql, on: session, autoLimit: nil))
        await buffer.waitUntilFinished()
        switch buffer.state {
        case .failed(let message):
            lastError = message
            return false
        case .cancelled:
            // Stopped on the server, so it opened or ended nothing.
            lastError = DriverError.cancelled.localizedDescription
            return false
        case .running, .complete:
            lastError = nil
        }
        isActive = activeAfter
        return true
    }

    /// Asked after a failed COMMIT or ROLLBACK and before a run inside an
    /// open transaction, because a server can end a transaction on its own.
    private func serverTransactionState(of session: Session) async -> ServerTransactionState {
        guard let reporter = session.connection as? any TransactionStateReporting else { return .unknown }
        return await reporter.serverTransactionState()
    }
}
