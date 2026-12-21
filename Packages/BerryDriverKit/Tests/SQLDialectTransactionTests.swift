import BerryDriverKit
import BerryDriverTestKit
import Testing

@Suite("SQLDialect transaction statement")
struct SQLDialectTransactionTests {
    /// A dialect that does not override `beginTransactionSQL()` sends a plain
    /// `BEGIN`, which SQLite, PostgreSQL and MySQL all read as the start of a
    /// transaction.
    @Test func defaultIsBegin() {
        #expect(TestSQLDialect().beginTransactionSQL() == "BEGIN")
        #expect(SQLiteDialect().beginTransactionSQL() == "BEGIN")
    }
}
