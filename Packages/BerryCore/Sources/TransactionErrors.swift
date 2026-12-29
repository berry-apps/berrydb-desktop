import BerryDriverKit
import Foundation

/// One statement of a `TransactionScope` that failed.
public struct StatementFailure: Sendable {
    /// Its position among the statements the scope was given, from 0.
    public let index: Int
    /// The line of the script it starts on, when it comes from one.
    public let line: Int?
    public let error: any Error

    public var message: String { error.localizedDescription }
}

extension Session {
    /// Whether a statement that failed with `error`, outside a transaction,
    /// can be applied all the same: no answer to it arrived, or the answer
    /// leaves it open, which a driver reports as `connectionLost` too
    /// (`DriverError.writeOutcomeUnknownAfterServerError`).
    public func mayHaveApplied(_ error: any Error) -> Bool {
        if error.isCancellation { return true }
        return switch error as? DriverError {
        case .connectionFailed, .connectionLost: true
        default: false
        }
    }
}

/// Another program or connection kept the lock that a transaction needs to
/// begin or to be saved, or a statement on its own needs, for longer than this
/// connection waits. Nothing was saved.
public struct DatabaseLockedError: LocalizedError, Sendable, Equatable {
    public init() {}

    public var errorDescription: String? {
        "The database is in use by another program. Nothing was changed. Try again, or close it there first."
    }
}

extension Error {
    /// This error where it is certain that it left nothing saved, which a
    /// refusal for a lock then says.
    var savingNothing: any Error {
        guard case .queryFailed(_, _, let fields?)? = self as? DriverError, fields.isSQLiteLock else { return self }
        return DatabaseLockedError()
    }
}

/// A run stopped at a failed statement, and statements before it stay
/// applied: the engine has no transactions, or commits each schema change on
/// its own.
public struct PartialApplyError: LocalizedError, Sendable {
    /// The statements that stay applied, in order, with secrets such as a
    /// new user's password masked.
    public let applied: [String]
    /// The statement `failedAt` is about, masked the same way.
    public let failedStatement: String
    /// The statements after it, which were not sent, masked the same way.
    public let notRun: [String]
    /// How many statements the run held.
    public let total: Int
    public let failedAt: StatementFailure

    /// Whether the failed statement can be applied all the same, see
    /// `Session.mayHaveApplied`.
    public let failedMayBeApplied: Bool
    /// The statements that bring back what the applied ones removed for a
    /// later one to replace.
    public var restoring: [String] = []

    public var errorDescription: String? {
        "\(applied.count) of \(total) statements were applied and stay in the database. The next one failed: \(failedAt.message)"
    }
}

/// A statement failed and nothing of the run stays applied. Thrown only where
/// the caller asked for it with `namesFailure`.
public struct UndoneApplyError: LocalizedError, Sendable {
    /// With secrets masked, as in `PartialApplyError`.
    public let failedStatement: String
    public let failedAt: StatementFailure
    public let total: Int
    /// Whether the failed statement can be applied all the same, see
    /// `Session.mayHaveApplied`.
    public let failedMayBeApplied: Bool

    public var errorDescription: String? { failedAt.message }
}

/// Every statement ran, and the answer to what makes them permanent did not
/// come, so nobody knows whether they are applied. Thrown only where the
/// caller asked for it with `namesFailure`.
public struct UnconfirmedApplyError: LocalizedError, Sendable {
    public let cause: any Error
    public let total: Int

    public var errorDescription: String? { cause.localizedDescription }
}

extension Error {
    /// What the server or the driver reported, where this error adds how far
    /// a run came.
    var ofStatement: any Error {
        switch self {
        case let partial as PartialApplyError: partial.failedAt.error
        case let undone as UndoneApplyError: undone.failedAt.error
        case let unconfirmed as UnconfirmedApplyError: unconfirmed.cause
        default: self
        }
    }
}

/// A statement that opens or ends a transaction was given to a scope that
/// holds one. It was not sent: a COMMIT would have saved half of the run,
/// and a ROLLBACK would have undone statements already reported as run.
public struct TransactionControlRefused: LocalizedError, Sendable {
    /// The line of the script the statement starts on, when it comes from one.
    public let line: Int?

    public var errorDescription: String? {
        "The statement opens or ends a transaction, so it cannot run inside the one that wraps this run."
    }
}

/// The caller asked to commit although a statement had failed and was not
/// undone, so the transaction was rolled back and nothing was saved.
public struct TransactionRolledBackOnCommit: LocalizedError, Sendable {
    /// What the failed statement reported.
    public let cause: any Error

    public var errorDescription: String? {
        "The transaction was rolled back because a statement in it failed: \(cause.localizedDescription)"
    }
}

/// An error ended the whole transaction on the server, as a deadlock does on
/// MySQL, so what ran before it is undone too and the run cannot go on.
public struct TransactionEndedByServer: LocalizedError, Sendable {
    /// What the statement that ended it reported.
    public let cause: any Error

    public var errorDescription: String? {
        "The error ended the transaction, so nothing of this run was saved: \(cause.localizedDescription)"
    }
}

/// The session already holds a transaction, and what was asked for cannot
/// run inside it without ending it or guessing whose it is. Nothing of it
/// was sent.
public enum OpenTransactionRefusal: LocalizedError, Sendable, Equatable {
    /// Something other than the app's manual transaction opened it, on an
    /// engine whose connection does not report the transaction's state.
    case openedElsewhere
    /// The statements cannot run in a transaction, on an engine whose other
    /// schema changes can.
    case standsAlone
    /// The engine commits the open transaction at each schema change.
    case schemaChange
    /// As `schemaChange`, with autocommit off, so another transaction is open
    /// as soon as one ends.
    case schemaChangeWithoutAutocommit
    /// A statement of a script can commit the open transaction.
    case statementMayCommit(line: Int?)
    /// As `statementMayCommit`, with autocommit off.
    case statementMayCommitWithoutAutocommit(line: Int?)
    /// A rollback of the open transaction would take a change of an account
    /// back that was reported as made.
    case accountChange

    public var errorDescription: String? {
        switch self {
        case .openedElsewhere:
            "A transaction opened in the editor is still open. Commit or roll back first."
        case .standsAlone:
            "A transaction is open, and these statements can't run inside it. Commit or roll back first."
        case .schemaChange:
            "A transaction is open, and this database commits it at each schema change. Commit or roll back first."
        case .schemaChangeWithoutAutocommit:
            "Autocommit is off, so a transaction is always open, and this database commits it at each schema change. Commit or roll back, then run SET autocommit = 1."
        case .statementMayCommit:
            "The statement can commit the transaction that was already open, so it was not run. Commit or roll back first."
        case .statementMayCommitWithoutAutocommit:
            "The statement can commit the transaction that is always open while autocommit is off, so it was not run. Commit or roll back, then run SET autocommit = 1."
        case .accountChange:
            "A transaction is open. A change to an account made in it would be undone with it. Commit or roll back first."
        }
    }
}

/// An error ended the transaction that was open before the run, so the work
/// done in it earlier is undone with the run.
public struct OpenTransactionLost: LocalizedError, Sendable {
    /// What the statement that ended it reported.
    public let cause: any Error

    public var errorDescription: String? {
        "The error also ended the transaction that was open, so everything done in it was undone: \(cause.localizedDescription)"
    }
}
