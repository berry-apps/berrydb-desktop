import BerryDriverKit

/// A connection that also takes a query language whose answer has columns, as
/// ES|QL of Elasticsearch has. The rows come as those of an SQL statement do,
/// and so do the errors, which are `DriverError`.
public protocol RowQueryConnection: DataSourceConnection {
    /// Ending the stream cancels the query on the server. Nothing is
    /// confirmed here, as in `write`.
    nonisolated func rows(of query: String) -> AsyncThrowingStream<ResultEvent, Error>
}
