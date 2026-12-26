import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

/// Tests of the engine-neutral part of `TransactionDialect` and of the
/// SQLite preset, which the SQLite and libSQL drivers share. The presets of
/// the other engines are checked through the dialect of each driver.
@Suite("Transaction dialect")
struct TransactionDialectTests {
    @Test func sqliteSpellsEachStatement() {
        let transactions = SQLiteDialect().transactions
        #expect(transactions.support == .sql)
        #expect(transactions.ddl == .transactional)
        #expect(transactions.begin == "BEGIN")
        #expect(transactions.commit == "COMMIT")
        #expect(transactions.rollback == "ROLLBACK")
        #expect(transactions.savepoint("s") == "SAVEPOINT s")
        #expect(transactions.rollbackToSavepoint("s") == "ROLLBACK TO SAVEPOINT s")
        #expect(transactions.releaseSavepoint("s") == "RELEASE SAVEPOINT s")
    }

    /// The libSQL connection keeps its HTTP stream open for a statement whose
    /// first word is `BEGIN` or `SAVEPOINT`, and reads the end of a
    /// transaction from `COMMIT`, `ROLLBACK` and `RELEASE`. A statement
    /// opening with any other word, such as `START TRANSACTION`, would close
    /// the stream and with it the transaction.
    @Test func libSQLStatementsStartWithWordsTheDriverTracks() {
        let transactions = SQLiteDialect().transactions
        let statements: [String?] = [
            transactions.begin, transactions.commit, transactions.rollback, transactions.savepoint("s"),
            transactions.rollbackToSavepoint("s"), transactions.releaseSavepoint("s"),
        ]
        let firstWords: [Substring?] = statements.map { $0?.split(separator: " ").first }
        #expect(firstWords == ["BEGIN", "COMMIT", "ROLLBACK", "SAVEPOINT", "ROLLBACK", "RELEASE"])
    }

    /// An engine without transactions has no statement to send at all, so a
    /// caller cannot open something it believes to be a transaction.
    @Test func noneHasNoStatements() {
        let transactions = TransactionDialect.none
        #expect(transactions.support == .none)
        #expect(transactions.ddl == .notApplicable)
        #expect(transactions.begin == nil)
        #expect(transactions.commit == nil)
        #expect(transactions.rollback == nil)
        #expect(transactions.savepoint("s") == nil)
        #expect(transactions.rollbackToSavepoint("s") == nil)
        #expect(transactions.releaseSavepoint("s") == nil)
        #expect(!transactions.isTransactionControl("COMMIT"))
        #expect(!transactions.mayCommitImplicitly("CREATE TABLE t (id INT)"))
        #expect(!transactions.mayEndTransactionUnannounced("COMMIT", failed: true))
    }

    @Test(arguments: [
        "BEGIN", "begin immediate", "BEGIN EXCLUSIVE TRANSACTION", "COMMIT", "commit;", "END", "END TRANSACTION",
        "ROLLBACK", "ROLLBACK TO a", "SAVEPOINT a", "RELEASE a",
        "  \n-- a comment\nCOMMIT", "/* a comment */ COMMIT", "/**/COMMIT",
    ])
    func sqliteTransactionControl(statement: String) {
        #expect(SQLiteDialect().transactions.isTransactionControl(statement))
    }

    /// The word only counts where the statement starts.
    @Test(arguments: [
        "INSERT INTO t VALUES ('COMMIT')", "-- COMMIT\nSELECT 1", "/* COMMIT */ SELECT 1", "SELECT \"commit\" FROM t",
        "CREATE TRIGGER g AFTER INSERT ON t BEGIN DELETE FROM u; END", "COMMITTED", "", "-- COMMIT",
        "UPDATE t SET a = 1", "'COMMIT'",
    ])
    func notSQLiteTransactionControl(statement: String) {
        #expect(!SQLiteDialect().transactions.isTransactionControl(statement))
    }

    /// SQLite runs schema changes inside the transaction, so none commits it.
    @Test func sqliteSchemaChangesCommitNothing() {
        #expect(!SQLiteDialect().transactions.mayCommitImplicitly("CREATE TABLE t (id INT)"))
    }

    /// `TestSQLDialect` keeps the plain statements unless a test asks for
    /// another engine's.
    @Test func testDialectTakesAnotherEnginesStatements() {
        #expect(TestSQLDialect().transactions == .sqlite)
        #expect(TestSQLDialect(transactions: .transactSQL).transactions.begin == "BEGIN TRANSACTION")
    }

    /// Shown for a BEGIN, COMMIT or ROLLBACK typed on an engine without
    /// transactions, so both languages have to say that nothing is undone.
    @Test(arguments: ["en", "vi"])
    func theRefusalOfATransactionStatementIsTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        let key = "%@ has no BEGIN, COMMIT or ROLLBACK. Each statement is saved as it runs and cannot be rolled back."
        #expect(strings[key]?.contains("%@") == true)

        let error = DriverError.transactionStatementUnsupported(by: "DynamoDB")
        #expect(error.localizedDescription.contains("DynamoDB"))
    }

    /// A driver that opens a transaction for each statement has to know
    /// whether the user has one open.
    @Test(arguments: [
        ("BEGIN", .opens), ("/* a */ start transaction read only", .opens), ("COMMIT", .closes), ("ROLLBACK WORK", .closes),
        ("COMMIT AND CHAIN", .opens), ("ROLLBACK AND NO CHAIN", .closes), ("ROLLBACK TO SAVEPOINT a", nil), ("SAVEPOINT a", nil),
        ("SELECT 1", nil),
    ] as [(String, TransactionDialect.Boundary?)])
    func aStatementOpensOrClosesATransaction(sql: String, boundary: TransactionDialect.Boundary?) {
        #expect(TransactionDialect.postgres.boundary(sql) == boundary)
        #expect(TransactionDialect.mysql.boundary(sql) == boundary)
    }

    /// What is said when the app did not run or save something, so both
    /// languages have it. The text read back is in the language the tests run
    /// in.
    @Test(arguments: [
        (
            DriverError.commitRolledBack,
            "Nothing was saved. A statement in this transaction had failed, so the server rolled the transaction back instead of committing it."
        ),
        (.changeRunning, "Changes are still being applied on this connection. Commit or roll back once that is done."),
        (.transactionUndone, "This was not run. An error undid the open transaction while it was waiting for its turn."),
        (.refusedReadOnly(.change), "This connection is read-only. This would change something, so it was not sent."),
        (.refusedReadOnly(.unrecognized), "This connection is read-only. This is not known to only read, so it was not sent."),
        (
            .refusedReadOnly(.endsMode),
            "This connection is read-only. This would end the read-only mode, so it was not sent. Turn the mode off in the settings of the connection, then connect again."
        ),
        (.refusedReadOnly(.file), "This connection is read-only. Scripts, backups and files of rows cannot be brought in."),
        (
            .refusedReadOnly(.repeatedBatch),
            "This connection is read-only. A batch that GO repeats does not run there. Remove the number after GO to run it once."
        ),
    ])
    func whatWasNotDoneIsTranslated(error: DriverError, key: String) throws {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources")
        let texts = try ["en", "vi"].map { language in
            let file = resources.appendingPathComponent("\(language).lproj/Localizable.strings")
            let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
            return try #require(strings[key])
        }
        #expect(texts[0] == key)
        #expect(texts[1] != key)
        #expect(texts.contains(error.localizedDescription))
    }
}
