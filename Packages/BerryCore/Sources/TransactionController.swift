import BerryDriverKit
import Foundation
import Observation

/// Manual transaction control for the SQL editor.
///
/// State is connection-scoped: the workspace shares one physical connection,
/// so a transaction opened here spans every editor tab on that session. When
/// `autoCommit` is off, the editor calls `beginIfNeeded` before running, and
/// the user ends the transaction with Commit or Rollback. BEGIN/COMMIT/ROLLBACK
/// go through the single SQL path (N1), so history still records them.
///
/// Scope note: the grid's inline-edit apply (L3) wraps its own transaction and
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
        guard !autoCommit, !isActive else { return true }
        return await run(session.dialect.beginTransactionSQL(), session: session, activeAfter: true)
    }

    @discardableResult
    public func begin(session: Session) async -> Bool {
        await run(session.dialect.beginTransactionSQL(), session: session, activeAfter: true)
    }

    /// Returns false when COMMIT failed. `lastError` keeps the failure even
    /// when the server reports that the transaction already ended, since its
    /// work was then rolled back rather than committed.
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
                // Taken as ended. A server refuses ROLLBACK when it holds no
                // transaction, as SQL Server does with error 3903 after an
                // error aborted the transaction on its own
                // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql,
                // https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-3000-to-3999).
                // Keeping it would leave Commit and Rollback failing with no
                // way to end a transaction that no longer exists. The tracker
                // still has the open transaction its BEGIN recorded, so it is
                // cleared too, or a read on another connection would stay
                // held back for it.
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
        if on, isActive {
            _ = await commit(session: session)
        }
    }

    private func run(_ sql: String, session: Session, activeAfter: Bool) async -> Bool {
        let buffer = ResultBuffer()
        buffer.consume(QueryService.execute(sql, on: session, autoLimit: nil))
        await buffer.waitUntilFinished()
        if case .failed(let message) = buffer.state {
            lastError = message
            return false
        }
        lastError = nil
        isActive = activeAfter
        return true
    }

    /// Asked after a failed COMMIT or ROLLBACK, because a server can end a
    /// transaction on its own and then refuse to end it again.
    private func serverTransactionState(of session: Session) async -> ServerTransactionState {
        guard let reporter = session.connection as? any TransactionStateReporting else { return .unknown }
        return await reporter.serverTransactionState()
    }
}
