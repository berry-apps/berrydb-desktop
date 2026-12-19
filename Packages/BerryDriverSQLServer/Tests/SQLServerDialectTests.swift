import BerryDriverKit
import Testing

@testable import BerryDriverSQLServer

/// Pure `SQLDialect` string generation. Unlike `SQLServerConformanceTests`,
/// these tests touch no server, so they run without `BERRYDB_TEST_SQLSERVER`.
@Suite("SQL Server dialect (no live server needed)")
struct SQLServerDialectTests {
    /// A plain `BEGIN` starts a T-SQL `BEGIN...END` block, so the dialect
    /// spells out `BEGIN TRANSACTION`. The app reads the dialect through
    /// `any SQLDialect`, so the override must be the protocol requirement's
    /// implementation, not a method only the concrete type sees.
    @Test func opensATransactionWithBeginTransaction() {
        #expect(SQLServerDialect().beginTransactionSQL() == "BEGIN TRANSACTION")
        let dialect: any SQLDialect = SQLServerDriver.dialect
        #expect(dialect.beginTransactionSQL() == "BEGIN TRANSACTION")
    }
}
