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

/// A connection that says which database it is in without sending anything,
/// so also while a statement runs on it. Found with
/// `as? any CurrentDatabaseAnnouncing`.
public protocol CurrentDatabaseAnnouncing: DriverConnection {
    /// The current database as of the end of the last command, also one that
    /// failed. Nil when the name is not known for certain, or the connection
    /// can no longer be used.
    nonisolated var announcedDatabase: String? { get }

    /// Whether `announcedDatabase` is nil because it is certain that no
    /// database is selected.
    nonisolated var hasNoDatabase: Bool { get }
}

extension CurrentDatabaseAnnouncing {
    /// SQL Server always has one.
    public nonisolated var hasNoDatabase: Bool { false }
}
