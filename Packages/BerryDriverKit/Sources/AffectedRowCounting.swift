import Foundation

/// A connection whose `execute` does not say how many rows a statement
/// changed, or says it in a way a trigger can alter, and that can find out
/// when asked. Grid edits ask: the count tells whether the row was still the
/// one that was read. A driver whose `execute` already reports the statement's
/// own count does not need this.
public protocol AffectedRowCounting: DriverConnection {
    /// Runs `sql`, one statement that returns no rows, as `execute(_:)` does.
    /// `QueryStats.rowsAffected` is the number of rows this statement itself
    /// changed, without those its triggers changed: 0 when it changed none,
    /// nil only when the server did not say. With `database` it runs only
    /// while that database is current, as `DatabaseSwitching.execute(_:in:)`.
    nonisolated func executeCountingRows(
        _ sql: String, in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error>
}
