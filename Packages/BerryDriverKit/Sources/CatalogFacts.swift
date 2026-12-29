/// What has to be known of a database and of the account to read its catalog
/// beside that of another one.
public struct CatalogFacts: Sendable, Equatable, Codable {
    /// The database a name without one belongs to.
    public var database: String?
    /// The collation of columns that name none, in the words of the engine.
    /// Nil where each table has its own.
    public var collation: String?
    /// Whether it is certain that the account sees every table and view and
    /// all of their rules. False where that cannot be told.
    public var seesEverything: Bool
    /// The version of the server in its own words, where it came with the
    /// others.
    public var version: String?
    /// MySQL and MariaDB: the `sql_mode` in which a statement made of what
    /// was read will run. It is the one of a session and not of the database,
    /// so it is not kept with the others.
    public var sqlMode: String?

    private enum CodingKeys: String, CodingKey { case database, collation, seesEverything, version }

    public init(database: String?, collation: String?, seesEverything: Bool, version: String? = nil) {
        self.database = database
        self.collation = collation
        self.seesEverything = seesEverything
        self.version = version
    }
}

/// An introspector that tells more about what it reads.
public protocol CatalogFactsReading: Sendable {
    /// - Parameter scope: what is read of the catalog, for which the rights of
    ///   the account count.
    func catalogFacts(scope: SchemaScope) async throws -> CatalogFacts
}
