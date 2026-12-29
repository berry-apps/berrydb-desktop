import BerryDriverKit

extension SQLServerIntrospector: CatalogFactsReading {
    /// The server leaves out what an account has no permission on. A DENY on
    /// one object outweighs a permission on the whole database, and the row
    /// that would tell of it is left out as well
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/metadata-visibility-configuration,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-database-permissions-transact-sql).
    /// Only the accounts whose permissions are not checked are certain to see
    /// everything: a member of `sysadmin` and `dbo`, whose id is 1
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/permissions-database-engine).
    public func catalogFacts(scope: SchemaScope) async throws -> CatalogFacts {
        let row = try await connection.readCatalog(
            """
            SELECT CONVERT(nvarchar(128), DB_NAME()), CONVERT(nvarchar(128), DATABASEPROPERTYEX(DB_NAME(), 'Collation')),
                   CASE WHEN IS_SRVROLEMEMBER('sysadmin') = 1 OR USER_ID() = 1 THEN 1 ELSE 0 END,
                   CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion'))
            """, in: database
        ).first
        return CatalogFacts(
            database: row?.text(0), collation: row?.text(1), seesEverything: row?.integer(2) == 1, version: row?.text(3)
        )
    }
}
