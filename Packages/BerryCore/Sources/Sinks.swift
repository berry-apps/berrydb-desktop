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
        /// Stopped after it was sent, and nothing says how it ended. It can
        /// have changed something.
        case unconfirmed
    }

    public let profileID: UUID?
    public let sql: String
    /// Nil when it is not known or there is none.
    public let database: String?
    public let startedAt: Date
    public let duration: Duration
    public let status: Status
    public let rowCount: Int?
    public let errorMessage: String?

    public init(
        profileID: UUID?, sql: String, startedAt: Date, duration: Duration,
        status: Status, rowCount: Int?, errorMessage: String?, database: String? = nil
    ) {
        self.profileID = profileID
        self.sql = sql
        self.database = database
        self.startedAt = startedAt
        self.duration = duration
        self.status = status
        self.rowCount = rowCount
        self.errorMessage = errorMessage
    }
}

/// History sink — implemented by the persistence layer and wired at startup.
/// BerryCore stays decoupled from BerryStore;
/// the adapter lives in the UI/wiring layer.
public protocol QueryHistorySink: Sendable {
    func record(_ statement: ExecutedStatement)
}

/// Digital Twin seed: receives the object
/// list on every schema refresh; the implementation dedupes by digest.
public protocol SchemaSnapshotSink: Sendable {
    func recordSnapshot(profileID: UUID?, objects: [SchemaObject])
}
