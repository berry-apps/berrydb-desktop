import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// A MySQL or MariaDB executable comment that some servers run and others
/// skip makes one text two statements, and both have to be asked about. What
/// the servers do with these texts is checked by
/// `MySQLSkippedCommentServerTests`.
@Suite("Skipped MySQL comments")
struct SkippedCommentTests {
    private func classify(_ sql: String, _ driver: DriverID? = .mysql) -> [ClassifiedOperation] {
        DangerGuard.classify(sql, driver: driver)
    }

    private func effects(_ sql: String) -> [WriteEffect] { classify(sql).map(\.effect) }

    private func level(_ sql: String, isProduction: Bool = true) -> DangerLevel {
        DangerGuard.classify(
            sql, isProduction: isProduction, driver: .mysql,
            target: WriteTarget(sessionID: UUID(), connectionName: "Orders", databaseName: "appdb", driver: .mysql)
        )
    }

    // MARK: Both readings count

    @Test(arguments: [
        "/*!999999 SHOW */", "/*!999999 SELECT a FROM */", "/*!80000 SHOW */", "/*!50700 SHOW */", "/*M!100100 SHOW */",
        "/*!100100 SHOW */", "/*!999999 WITH c AS (SELECT 1) SELECT a FROM */", "/*!999999 (SELECT 1) UNION */",
        "/*!999999 DESC */", "/*!999999 (SELECT a FROM t) */", "/* a */ /*!999999 SHOW */ -- b\n",
        "/*!999999 SELECT ' */",
    ])
    func aWriteBehindASkippedCommentIsAskedAbout(prefix: String) {
        let tail = prefix.contains("'") ? " -- ' */" : ""
        #expect(effects("\(prefix) DROP TABLE t\(tail)").contains(.schemaDrop(.drop)))
        #expect(level("\(prefix) DROP TABLE t\(tail)", isProduction: false) == .confirm(.dropObject))
        #expect(level("\(prefix) FLUSH TABLES\(tail)") != .safe)
        #expect(level("\(prefix) SET GLOBAL max_connections = 5\(tail)") != .safe)
    }

    @Test func aWriteInsideASkippedCommentIsStillAskedAbout() {
        #expect(level("SELECT 1 /*!999999 INTO OUTFILE 'x' */") != .safe)
        #expect(level("/*!80000 DROP TABLE t */") != .safe)
        #expect(level("/*M!100100 DROP TABLE t */ SELECT 1") != .safe)
    }

    /// The WHERE counts only for the servers that read it.
    @Test func aSkippedWhereLeavesTheWriteUntargeted() {
        #expect(level("DELETE FROM t /*!999999 WHERE id = 1 */") == .confirm(.deleteWithoutWhere))
        #expect(level("UPDATE t SET a = 1 /*!999999 WHERE id = 1 */", isProduction: false) == .confirm(.updateWithoutWhere))
        #expect(level("DELETE FROM t /*!50100 WHERE id = 1 */") == .confirm(.writeOnProduction))
    }

    /// The name to type is the object's only when every server drops it.
    @Test func theTypedNameIsTheOneEveryServerDrops() {
        #expect(level("DROP TABLE /*!80000 IF EXISTS */ t") == .typedConfirm(objectName: "t", reason: .dropOnProduction))
        #expect(level("DROP TABLE /*!999999 a -- */ b\n") == .typedConfirm(objectName: "appdb", reason: .dropOnProduction))
        #expect(level("/*!999999 SHOW */ DROP TABLE t") == .typedConfirm(objectName: "t", reason: .dropOnProduction))
    }

    /// One server runs the older comment and skips the newer one.
    @Test func eachVersionIsAStatementOfItsOwn() {
        #expect(level("/*!999999 SELECT a FROM */ /*!80000 FLUSH TABLES */") != .safe)
        #expect(level("/*!80000 SHOW TABLES */ /*!80400 LIKE */ /*!999999 'a' */ /*M!100100 FLUSH TABLES */") != .safe)
        let many = (0..<40).map { "/*!\(80000 + $0) a, */" }.joined(separator: " ")
        #expect(effects("SELECT \(many) 1") == [.read, .unknown])
    }

    // MARK: Texts whose readings cannot be told apart

    @Test(arguments: [
        // Nested, and a quote, a line comment and a separator across the end.
        "SHOW /*!999999 a /* b */ c */ TABLES", "SHOW /*!999999 a /*!999999 b */ c */ TABLES",
        "SELECT 1 /*!50000 /*!50000 INTO OUTFILE 'x*/ */ # ' */ \n",
        "SELECT /*!999999 '*/' */ 1", "SELECT 1 /*!999999 # */\n */", "SHOW TABLES /*!80000 ; */", "SHOW /*!80000 TABLES",
        // Split words, and a sixth digit only MariaDB reads as the version's.
        "SHOW TAB/*!999999 a */LES", "SELECT 1/*!80000 */0", "SELECT 1 /*!120000' */ INTO OUTFILE 'x' -- ' */",
        "SELECT /*!123456*/ 1",
        // To a server that skips the comment, `/*` in a string or a line
        // comment opens one level more, so it ends the comment later.
        "/*!999999 SHOW '/*' */ SELECT ' */ DROP TABLE t -- '", "/*!80000 SHOW \"/*\" */ SELECT ' */ FLUSH TABLES -- '",
        "SHOW /*M!100100 # /*\n */ TABLES",
    ])
    func anUnprovenTextIsAskedAboutOnProduction(sql: String) {
        #expect(effects(sql).contains(.unknown))
        #expect(level(sql) != .safe)
    }

    // MARK: What stays as it was

    @Test(arguments: [
        "SELECT /*!80000 a, */ b FROM t", "SHOW /*!80000 EXTENDED */ TABLES", "/*!999999 SHOW TABLES */",
        "SELECT a FROM t /*!999999 WHERE id = 1 */", "SELECT /*!40001 SQL_NO_CACHE */ * FROM `t`",
        "/*!50100 SHOW */ TABLES", "/*! SHOW */ TABLES", "/*!50100 SELECT a /* b */ FROM t */",
        "SELECT CONCAT(user, '@') FROM mysql.user u /*!80001 LEFT JOIN mysql.role_edges e ON u.user = e.from_user */ "
            + "/*M!100005 WHERE is_role='N' */",
        "SELECT '/*!999999 ' FROM t", "SELECT 1 /* /*!999999 a */",
    ])
    func aReadInEveryReadingIsARead(sql: String) {
        #expect(effects(sql) == [.read])
        #expect(level(sql) == .safe)
    }

    /// The statements mysqldump 8.4 and mariadb-dump 11.8 write around the
    /// data, with a comment for a server newer than some
    /// (client/mysqldump.cc and sql/sql_show.cc of mysql/mysql-server,
    /// branch 8.4, and client/mysqldump.cc of MariaDB/server, branch 11.8).
    private static let dumpStatements: [(String, WriteEffect)] = [
        ("/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */", .sessionState),
        ("/*!50503 SET NAMES utf8mb4 */", .sessionState),
        ("/*!40014 SET @OLD_UNIQUE_CHECKS=@@UNIQUE_CHECKS, UNIQUE_CHECKS=0 */", .sessionState),
        ("/*!80000 SET SESSION information_schema_stats_expiry=0 */", .sessionState),
        ("/*!80018 SET SESSION show_create_table_skip_secondary_engine=1 */", .sessionState),
        ("/*M!100101 SET LOCAL SQL_LOG_OFF=0, LOCAL LOG_SLOW_QUERY=0 */", .sessionState),
        ("/*M!100616 SET @OLD_NOTE_VERBOSITY=@@NOTE_VERBOSITY, NOTE_VERBOSITY=0 */", .sessionState),
        ("/*M!100616 SET NOTE_VERBOSITY=@OLD_NOTE_VERBOSITY */", .sessionState),
        ("SET @@GLOBAL.GTID_PURGED=/*!80000 '+'*/ '3e11fa47-71ca-11e1-9e33-c80aa9429562:1-5'", .serverSideEffect),
        ("""
            CREATE DATABASE /*!32312 IF NOT EXISTS*/ `shop` /*!40100 DEFAULT CHARACTER SET utf8mb4 */ \
            /*!80016 DEFAULT ENCRYPTION='N' */
            """, .schemaChange),
        ("""
            CREATE TABLE `t` (`a` int DEFAULT NULL /*!80023 INVISIBLE */, `g` point NOT NULL /*!80003 SRID 0 */, \
            KEY `k` (`a`) /*!80000 INVISIBLE */, CONSTRAINT `c` CHECK ((`a` > 0)) /*!80016 NOT ENFORCED */)
            """, .schemaChange),
        ("""
            /*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `g` AFTER INSERT ON `t` \
            FOR EACH ROW BEGIN /* a */ INSERT INTO u VALUES (1); END */
            """, .schemaChange),
    ]

    @Test(arguments: SkippedCommentTests.dumpStatements)
    func aDumpAsksForNoMoreThanItsStatements(sql: String, effect: WriteEffect) {
        #expect(effects(sql).first == effect)
        #expect(!effects(sql).contains(.unknown))
        #expect(level(sql) == (effect == .sessionState ? .safe : .confirm(.writeOnProduction)))
    }

    /// The first line of mariadb-dump has no `;`, so it opens the first
    /// statement of the file. It was never read as a SET.
    @Test func theSandboxLineOfMariaDBDumpAsksWhatItAsked() {
        let sql = "/*M!999999\\- enable the sandbox mode */ \n/*!40101 SET NAMES utf8mb4 */"
        #expect(level(sql) == .confirm(.unrecognizedOnProduction))
        #expect(level(sql, isProduction: false) == .safe)
    }

    /// No other engine runs the text of `/*! … */`.
    @Test(arguments: [DriverID.postgres, .sqlite, .sqlserver])
    func otherEnginesHaveOneReading(driver: DriverID) {
        #expect(classify("SELECT 1 /*!999999 a /*!80000 b */", driver).allSatisfy { $0.effect != .schemaDrop(.drop) })
        #expect(classify("/*!999999 a */ SELECT 1", driver).map(\.effect) == [.read])
    }

    @Test func classificationStaysLinear() {
        let versions = (0..<200).map { "/*!\(80000 + $0) a, */" }.joined(separator: " ")
        let same = String(repeating: "/*!80000 a, */ b, ", count: 2_000)
        for sql in ["SELECT \(versions) 1", "SELECT \(same) 1"] {
            #expect(DangerGuard.classificationSteps(sql, driver: .mysql) <= 60 * sql.unicodeScalars.count)
        }
    }

    // MARK: Passwords

    @Test(arguments: [
        "ALTER USER a IDENTIFIED BY /*!50000 'hunter2' */", "ALTER USER a IDENTIFIED BY /*!999999 a */ 'hunter2'",
        "/*!999999 SELECT ' */ ALTER USER a IDENTIFIED BY 'hunter2' -- ' */",
        "ALTER USER a /*!80000 IDENTIFIED BY 'hunter2' */ ACCOUNT LOCK",
        // No reading is the one of a server that skips the comment.
        "/*!999999 SHOW '/*' */ SELECT ' */ ALTER USER a IDENTIFIED BY 'hunter2' -- '",
        // The backslash before a quote has the text read without the lexer.
        "ALTER USER a IDENTIFIED BY /*!50000 'hunter2' */ COMMENT 'it\\'s'",
        "ALTER USER a IDENTIFIED BY /*!50000 _utf8mb4 'hunter2' */ COMMENT 'it\\'s'",
        "ALTER USER a IDENTIFIED BY /*!999999 a */ 'hunter2' COMMENT 'it\\'s'",
        "ALTER USER a IDENTIFIED BY /*M!100100 'other' */ 'hunter2' COMMENT 'it\\'s'",
    ])
    func aPasswordOfEitherReadingIsMasked(sql: String) {
        #expect(!SQLSecretRedactor.redact(sql, driver: .mysql).contains("hunter2"))
        #expect(classify(sql).allSatisfy { !$0.display.contains("hunter2") })
        #expect(!SQLSecretRedactor.redact(
            message: "near 'hunter2' at line 1", of: [sql], driver: .mysql
        ).contains("hunter2"))
        // The process list knows no engine.
        #expect(!SQLSecretRedactor.redact(sql, driver: nil).contains("hunter2"))
    }
}
