import Synchronization

/// Asks something to end, from any thread. It is asked once and for good, so
/// a request that comes late is about what it was made for and nothing else.
public final class StopRequest: Sendable {
    private let made = Atomic(false)

    public init() {}

    public func make() { made.store(true, ordering: .relaxed) }

    public var isMade: Bool { made.load(ordering: .relaxed) }
}

/// A connection that can end a query on the server once its reader keeps no
/// more rows, and leaves the session and an open transaction as they are.
/// Not for a server where a cancel ends the transaction, as on PostgreSQL:
/// there such a result is read to its end. Found with
/// `as? any EarlyEnding`, like `DatabaseSwitching`.
public protocol EarlyEnding: DriverConnection {
    /// Runs `sql`, one query that changes nothing, as `execute(_:)` does.
    /// With `database` it runs only while that is the current one, as
    /// `DatabaseSwitching.execute(_:in:)`. Once `enough` is made, the rows
    /// that follow may be left out, and the stream completes as if they had
    /// been sent.
    nonisolated func execute(
        _ sql: String, in database: String?, until enough: StopRequest
    ) -> AsyncThrowingStream<ResultEvent, Error>
}
