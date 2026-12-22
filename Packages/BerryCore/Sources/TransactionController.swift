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
        // Without transactions each statement stands on its own whatever the
        // mode, so there is nothing to open before the run.
        guard !autoCommit, session.supportsTransactions else { return true }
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
            isActive = false
        }
        return await begin(session: session)
    }

    /// Returns false when no transaction was opened, with the reason in
    /// `lastError`.
    @discardableResult
    public func begin(session: Session) async -> Bool {
        await run(\.begin, session: session, activeAfter: true)
    }

    /// Returns false when COMMIT failed. `lastError` keeps the failure even
    /// when the server reports that the transaction already ended, since its
    /// work may have been rolled back rather than committed.
    @discardableResult
    public func commit(session: Session) async -> Bool {
        guard isActive else { return true }
        guard await run(\.commit, session: session, activeAfter: false) else {
            // Without a report the transaction stays: a COMMIT can fail and
            // leave it open to be retried, as SQLite's does with SQLITE_BUSY
            // (https://www.sqlite.org/lang_transaction.html). Rollback then
            // ends one the server dropped.
            if await session.serverTransactionState() == .none { isActive = false }
            return false
        }
        return true
    }

    /// Returns false when ROLLBACK failed, with the failure in `lastError`,
    /// even when the transaction is taken as ended.
    @discardableResult
    public func rollback(session: Session) async -> Bool {
        guard isActive else { return true }
        guard await run(\.rollback, session: session, activeAfter: false) else {
            switch await session.serverTransactionState() {
            case .open:
                break
            case .none:
                // SQL Server reaches this once an error aborted the
                // transaction on its own: it then refuses ROLLBACK with
                // error 3903
                // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql,
                // https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-3000-to-3999).
                isActive = false
            case .unknown:
                // Taken as ended: a transaction that ROLLBACK cannot end
                // cannot be ended at all, so keeping it would leave Commit
                // and Rollback failing with no way out.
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

    private func run(
        _ statement: KeyPath<TransactionDialect, String?>, session: Session, activeAfter: Bool
    ) async -> Bool {
        guard session.supportsTransactions, let sql = session.dialect.transactions[keyPath: statement] else {
            lastError = DriverError.unsupported("\(session.driverDisplayName) has no transactions").localizedDescription
            return false
        }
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
}
