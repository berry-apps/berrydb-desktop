/// A connection whose server says how it runs a query.
public protocol QueryExplaining: DataSourceConnection {
    /// The server's own answer as Extended JSON. Without `limit` the server
    /// only chooses a plan. With one it runs the query, measures it, and gives
    /// up after that time; a query that writes is refused then. No document is
    /// returned either way.
    ///
    /// The query has a connection of its own, so it neither waits for others
    /// nor holds them up. Cancelling the task ends it on the server as well.
    nonisolated func explain(_ query: DataSourceQuery, measuring limit: Duration?) async throws -> String
}

public enum ExplainEnded: Error, Sendable, Equatable {
    /// The query was measured and not done within the time it was given.
    case timeLimit(Duration)
}
