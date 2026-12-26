import BerryDriverKit
import Foundation

/// Outcome of one executed statement, delivered to the history sink.
public struct ExecutedStatement: Sendable {
    public enum Status: String, Sendable {
        case success
        case failed
        /// Stopped, and it only read, as far as its text shows. A function
        /// it calls can write all the same; the server then said that it
        /// ended the statement.
        case cancelled
        /// Stopped or refused before it was sent, or undone by the server.
        case notCarriedOut = "not_sent"
        /// Stopped after it was sent, or its answer was lost, and nothing says
        /// how it ended. It can have changed something.
        case unconfirmed

        /// How a statement ended that `error` ended, and no stop.
        init(endedBy error: any Error) {
            self = (error as? DriverError)?.isWriteOutcomeUnknown == true ? .unconfirmed : .failed
        }
    }

    /// What became of the transaction a statement ran in. A statement that
    /// was no part of one is saved once it succeeds.
    public enum Transaction: String, Sendable {
        case saved, open, undone
    }

    public let profileID: UUID?
    /// The session it ran in, by which `QueryHistorySink.transactionEnded`
    /// finds it again.
    public let sessionID: UUID?
    public let sql: String
    /// Nil when it is not known or there is none.
    public let database: String?
    public let startedAt: Date
    public let duration: Duration
    public let status: Status
    public let rowCount: Int?
    public let errorMessage: String?
    /// As it was when the statement had ended. Nil for one that did not run
    /// to its end on the session's own connection, and for a text that undid
    /// something and also changes the schema. Beside a failure it is
    /// `open` when the connection was lost, so that nothing says whether the
    /// server went on.
    public let transaction: Transaction?
    /// When the transaction it ran in ended, for a statement that is recorded
    /// later than that. The end of one that is still open is told by
    /// `QueryHistorySink.transactionEnded`.
    public let settledAt: Date?

    public init(
        profileID: UUID?, sql: String, startedAt: Date, duration: Duration,
        status: Status, rowCount: Int?, errorMessage: String?, database: String? = nil,
        sessionID: UUID? = nil, transaction: Transaction? = nil, settledAt: Date? = nil
    ) {
        self.profileID = profileID
        self.sql = sql
        self.database = database
        self.startedAt = startedAt
        self.duration = duration
        self.status = status
        self.rowCount = rowCount
        self.errorMessage = errorMessage
        self.sessionID = sessionID
        self.transaction = transaction
        self.settledAt = settledAt
    }
}

/// History sink — implemented by the persistence layer and wired at startup.
/// BerryCore stays decoupled from BerryStore;
/// the adapter lives in the UI/wiring layer.
public protocol QueryHistorySink: Sendable {
    func record(_ statement: ExecutedStatement)
    /// The transaction left open by statements of the session was saved, or
    /// something in it was undone. After a ROLLBACK TO it is still open
    /// (`SessionStateTracker.state(for:)`), and which of its statements that
    /// undid is not told.
    func transactionEnded(sessionID: UUID, isSaved: Bool)
    /// The transaction left open by statements of the session can have been
    /// saved or undone, and nothing tells which: the COMMIT got no answer, or
    /// the connection was lost. The session can go on with another connection,
    /// so a later end that is told says nothing about these statements. A sink
    /// that passes statements on has to pass this on too.
    func transactionEndedUnknown(sessionID: UUID)
}

extension QueryHistorySink {
    public func transactionEnded(sessionID _: UUID, isSaved _: Bool) {}
    public func transactionEndedUnknown(sessionID _: UUID) {}
}

/// Digital Twin seed: receives the object
/// list on every schema refresh; the implementation dedupes by digest.
public protocol SchemaSnapshotSink: Sendable {
    func recordSnapshot(profileID: UUID?, objects: [SchemaObject])
}
