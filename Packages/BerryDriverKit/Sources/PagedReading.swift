import Foundation

/// Where a read that stopped at its row limit continues.
public struct PageCursor: Sendable {
    /// The statement the cursor continues. It travels with the position, so
    /// a caller resumes the read that ran even when the filter or the text
    /// it came from has been edited since.
    public let sql: String
    /// What the driver needs to continue. Only the driver that made it can
    /// read it.
    public let position: any Sendable

    public init(sql: String, position: any Sendable) {
        self.sql = sql
        self.position = position
    }
}

/// A connection whose SQL has no LIMIT clause, so the number of rows a
/// SELECT reads can only be bounded by how many pages are requested. Found
/// with `as? any PagedReading`, like `PartitionQuerying`.
///
/// `execute` on the same connection still reads every row, which an export
/// relies on. The caller that wants a bound asks for it here.
public protocol PagedReading: DriverConnection {
    /// Runs `sql` and stops once `rowBudget` rows (at least 1) have been
    /// delivered. When the read stopped before the end, the `QueryStats` of
    /// `.complete` carry the cursor to continue from; the connection may
    /// also stop with fewer rows, to bound the work done for a filter that
    /// matches little. A cursor does not promise that more rows exist.
    ///
    /// `resume` continues an earlier read of the same `sql` and reports the
    /// columns that read reported, so the new rows line up with the old
    /// ones. A statement that is not a SELECT runs as `execute` runs it.
    nonisolated func executePage(
        _ sql: String, rowBudget: Int, resume: PageCursor?
    ) -> AsyncThrowingStream<ResultEvent, Error>
}
