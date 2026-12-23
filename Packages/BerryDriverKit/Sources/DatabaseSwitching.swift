/// A connection on which a statement can change the current database, the one
/// a name without a database is looked up in. The app and the editor share a
/// connection, so a `USE` in the editor would send the app's own statements,
/// written for objects listed before it, to objects of the same name in
/// another database. Found with `as? any DatabaseSwitching`, like
/// `StatementBoundingConnection`.
public protocol DatabaseSwitching: DriverConnection {
    /// True when `SchemaObject.database` is the database, so a qualified name
    /// reaches the object whatever the current database is. False when it is
    /// a schema of the current database.
    nonisolated var objectNamesCarryDatabase: Bool { get }

    /// The current database, or nil when none is selected.
    func currentDatabase() async throws -> String?

    /// Runs `sql` as `execute(_:)` does, only while `database` is current.
    /// Otherwise the stream ends with `DriverError.databaseChanged` and the
    /// statement is not sent. No other statement of this connection runs
    /// between the check and `sql`.
    nonisolated func execute(_ sql: String, in database: String) -> AsyncThrowingStream<ResultEvent, Error>

    /// An introspector that reads `database` or fails with
    /// `DriverError.databaseChanged`, never another database.
    nonisolated func introspector(in database: String) -> any Introspector

    /// Whether the server takes both names for the same database.
    func isSameDatabase(_ name: String, _ other: String) async -> Bool
}
