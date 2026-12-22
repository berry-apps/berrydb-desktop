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
    /// leaves it open. DynamoDB's HTTP 500 does: "the operation may have
    /// succeeded or failed"
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Programming.Errors.html).
    /// The driver is checked too, because 500 means something else as the
    /// error number of another engine.
    public func mayHaveApplied(_ error: any Error) -> Bool {
        if error.isCancellation { return true }
        return switch error as? DriverError {
        case .connectionFailed, .connectionLost: true
        case .queryFailed(_, code: 500?): config.driver == .dynamodb
        default: false
        }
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

    public var errorDescription: String? {
        "\(applied.count) of \(total) statements were applied and stay in the database. The next one failed: \(failedAt.message)"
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
