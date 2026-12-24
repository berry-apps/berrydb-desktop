import BerryDriverKit
import Testing

@testable import BerryCore

@Suite("SQLLexer")
struct SQLLexerTests {
    /// The words at which a further statement starts without a `;`, in
    /// every statement of `sql`.
    private static func marks(_ sql: String, driver: DriverID?) -> [String] {
        let lexed = SQLLexer.lex(sql, driver: driver)
        return lexed.statements.flatMap { statement in
            statement.transactSQLBoundaries.map { statement.tokens[$0].text(in: sql).uppercased() }
        }
    }

    private static func texts(_ sql: String, driver: DriverID?) -> [[String]] {
        SQLLexer.lex(sql, driver: driver).statements.map { statement in
            statement.tokens.map { $0.text(in: sql) }
        }
    }

    // MARK: Statements and depth

    @Test func splitsTopLevelSemicolonsOnly() {
        let sql = "SELECT 1; SELECT (2;3); SELECT 'a;b' /* ; */ -- ;\n"
        #expect(Self.texts(sql, driver: nil) == [
            ["SELECT", "1", ";"],
            ["SELECT", "(", "2", ";", "3", ")", ";"],
            ["SELECT", "'a;b'"],
        ])
    }

    @Test func tracksParenthesisDepth() {
        let sql = "SELECT f(a, (b)) FROM t; SELECT (c)"
        let statements = SQLLexer.lex(sql, driver: .postgres).statements
        #expect(statements[0].tokens.map(\.depth) == [0, 0, 0, 1, 1, 1, 2, 1, 0, 0, 0, 0])
        #expect(statements[1].tokens.map(\.depth) == [0, 0, 1, 0])
    }

    @Test func exposesDollarQuotedBodyForPostgres() {
        let sql = "DO $body$ BEGIN DELETE FROM t; END $body$; SELECT 1"
        let lexed = SQLLexer.lex(sql, driver: .postgres)
        #expect(lexed.statements.count == 2)
        let body = lexed.statements[0].tokens[1]
        #expect(body.kind == .dollarBody(tag: "body"))
        #expect(body.dollarBodyText(in: sql) == " BEGIN DELETE FROM t; END ")
        #expect(lexed.hazards == [.dollarOpensToken])

        let mysql = SQLLexer.lex(sql, driver: .mysql)
        #expect(!mysql.statements.flatMap(\.tokens).contains { if case .dollarBody = $0.kind { true } else { false } })
    }

    // MARK: SQL Server statements without a semicolon

    @Test func flagsSecondTransactSQLStatementWithoutSemicolon() {
        let lexed = SQLLexer.lex("SELECT 1\nDELETE FROM t", driver: .sqlserver)
        #expect(lexed.statements.count == 1)
        #expect(lexed.statements[0].transactSQLBoundaries == [2])
    }

    @Test func transactSQLWriteAfterReadOnSameLineIsMarked() {
        #expect(Self.marks("SELECT 1 DELETE FROM t", driver: .sqlserver) == ["DELETE"])
    }

    /// A join hint. JOIN is reserved, so no MERGE statement has it as its table.
    @Test func transactSQLMergeJoinIsNotMarked() {
        #expect(Self.marks("SELECT 1 FROM t INNER MERGE JOIN u ON t.a = u.a", driver: .sqlserver).isEmpty)
        #expect(Self.marks("SELECT 1 FROM t LEFT MERGE JOIN u ON t.a = u.a DELETE FROM t", driver: .sqlserver) == ["DELETE"])
        #expect(Self.marks("SELECT 1 FROM t MERGE t USING u ON t.a = u.a WHEN MATCHED THEN DELETE;", driver: .sqlserver) == ["MERGE"])
        for table in ["[join]", "\"join\"", "dbo.[join]"] {
            let sql = "SELECT 1 MERGE \(table) USING u ON 1 = 1 WHEN MATCHED THEN DELETE;"
            #expect(Self.marks(sql, driver: .sqlserver) == ["MERGE"], "\(table)")
        }
    }

    @Test func transactSQLExecAfterReadIsMarked() {
        #expect(Self.marks("SELECT 1 EXEC sp_who", driver: .sqlserver) == ["EXEC"])
        for word in ["REVERT", "DEALLOCATE", "WRITETEXT", "UPDATETEXT", "SETUSER"] {
            #expect(Self.marks("SELECT 1 \(word) a", driver: .sqlserver) == [word])
        }
        #expect(Self.marks("SELECT name FROM t EXECUTE dbo.p @a = 1", driver: .sqlserver) == ["EXECUTE"])
    }

    @Test func transactSQLInsertSelectStaysOneStatement() {
        #expect(Self.marks("INSERT INTO t SELECT * FROM u", driver: .sqlserver).isEmpty)
        #expect(Self.marks("INSERT INTO t (a) EXEC dbo.p", driver: .sqlserver).isEmpty)
        #expect(Self.marks("INSERT INTO t SELECT a FROM u UNION ALL SELECT a FROM v", driver: .sqlserver).isEmpty)
        #expect(Self.marks("INSERT INTO t VALUES (1) SELECT 2", driver: .sqlserver) == ["SELECT"])
    }

    @Test func transactSQLUpdateSetStaysOneStatement() {
        #expect(Self.marks("UPDATE t SET a = 1 WHERE id = 1", driver: .sqlserver).isEmpty)
        #expect(Self.marks("WITH c AS (SELECT id FROM u) UPDATE t SET a = 1 FROM t JOIN c ON t.id = c.id",
                           driver: .sqlserver).isEmpty)
        #expect(Self.marks("UPDATE t SET a = 1 SET NOCOUNT ON", driver: .sqlserver) == ["SET"])
    }

    @Test func transactSQLMergeThenDeleteStaysOneStatement() {
        let sql = """
            MERGE INTO t USING s ON t.id = s.id
            WHEN MATCHED THEN UPDATE SET a = s.a
            WHEN NOT MATCHED BY SOURCE THEN DELETE
            WHEN NOT MATCHED THEN INSERT (id) VALUES (s.id);
            """
        #expect(Self.marks(sql, driver: .sqlserver).isEmpty)
    }

    @Test(arguments: [
        "ALTER TABLE t DROP COLUMN c",
        "ALTER TABLE dbo.t DROP COLUMN a, DROP CONSTRAINT f",
        "ALTER TABLE [dbo].[t] DROP CONSTRAINT IF EXISTS f",
        "ALTER TABLE t DROP COLUMN IF EXISTS c",
        "ALTER TABLE t DROP fk_t_u",
        "ALTER TABLE t ADD c int, d int",
        "ALTER TABLE t WITH CHECK ADD CONSTRAINT f CHECK (a > 0)",
    ])
    func transactSQLAlterTableDropColumnStaysOneStatement(_ sql: String) {
        #expect(Self.marks(sql, driver: .sqlserver).isEmpty)
    }

    @Test(arguments: [
        "ALTER TABLE t ADD CONSTRAINT f FOREIGN KEY (a) REFERENCES p (id) ON DELETE CASCADE ON UPDATE NO ACTION",
        "ALTER TABLE t ADD CONSTRAINT f FOREIGN KEY (a) REFERENCES p (id) ON DELETE SET NULL ON UPDATE SET DEFAULT",
        "CREATE TABLE t (a int REFERENCES p (id) ON DELETE CASCADE)",
    ])
    func transactSQLForeignKeyOnDeleteDoesNotSplit(_ sql: String) {
        #expect(Self.marks(sql, driver: .sqlserver).isEmpty)
    }

    @Test(arguments: [
        "GRANT SELECT, INSERT, UPDATE, DELETE ON t TO u WITH GRANT OPTION",
        "GRANT EXECUTE ON SCHEMA::dbo TO u",
        "DENY DELETE ON t TO u",
        "REVOKE CREATE TABLE, ALTER FROM u",
    ])
    func transactSQLGrantPrivilegeListDoesNotSplit(_ sql: String) {
        #expect(Self.marks(sql, driver: .sqlserver).isEmpty)
    }

    @Test(arguments: [
        "CREATE PROCEDURE p AS BEGIN DELETE FROM t WHERE id = 1 SELECT 1 END",
        "CREATE OR ALTER TRIGGER tr ON t AFTER INSERT AS UPDATE t SET a = 1",
        "ALTER VIEW v AS SELECT a FROM t UNION SELECT b FROM u",
        "CREATE FUNCTION f() RETURNS TABLE AS RETURN (SELECT 1 AS a)",
    ])
    func transactSQLCreateProcedureBodyDoesNotSplit(_ sql: String) {
        #expect(Self.marks(sql, driver: .sqlserver).isEmpty)
    }

    @Test(arguments: [
        "SELECT * FROM t WITH (NOLOCK)",
        "CREATE INDEX i ON t (a) WITH (ONLINE = ON)",
        "INSERT INTO t WITH (TABLOCK) SELECT * FROM u",
        "DELETE FROM t WITH (ROWLOCK) WHERE id = 1",
    ])
    func transactSQLTableHintWithDoesNotSplit(_ sql: String) {
        #expect(Self.marks(sql, driver: .sqlserver).isEmpty)
    }

    @Test func transactSQLWithRollbackImmediateDoesNotSplit() {
        #expect(Self.marks("ALTER DATABASE d SET SINGLE_USER WITH ROLLBACK IMMEDIATE", driver: .sqlserver).isEmpty)
        #expect(Self.marks("SELECT 1 WITH x AS (SELECT 2) SELECT * FROM x", driver: .sqlserver) == ["WITH"])
    }

    @Test func transactSQLDropTableIfExistsStaysOneStatement() {
        #expect(Self.marks("DROP TABLE IF EXISTS t", driver: .sqlserver).isEmpty)
        #expect(Self.marks("DROP PROCEDURE IF EXISTS dbo.p", driver: .sqlserver).isEmpty)
        #expect(Self.marks("DROP TABLE t IF EXISTS (SELECT 1) DROP TABLE u", driver: .sqlserver) == ["IF", "DROP"])
    }

    @Test(arguments: [
        ("SET NOCOUNT ON", "DELETE FROM t"),
        ("SET XACT_ABORT ON", "UPDATE t SET a = 1"),
        ("SET IDENTITY_INSERT t ON", "INSERT INTO t VALUES (1)"),
        ("SET ANSI_NULLS OFF", "DROP TABLE t"),
    ])
    func transactSQLSetOptionOnThenWriteIsMarked(_ option: String, _ write: String) {
        let lead = String(write.prefix { $0 != " " })
        #expect(Self.marks(option + "\n" + write, driver: .sqlserver) == [lead])
    }

    @Test func onContinuationNeedsReferentialAction() {
        let foreignKey = "ALTER TABLE t ADD CONSTRAINT f FOREIGN KEY (a) REFERENCES p (id) ON DELETE SET NULL"
        for driver in [nil, .postgres, .mysql, .sqlserver] as [DriverID?] {
            #expect(Self.marks(foreignKey, driver: driver).isEmpty, "\(String(describing: driver))")
        }
        #expect(Self.marks("ALTER TABLE t MODIFY c TIMESTAMP ON UPDATE CURRENT_TIMESTAMP", driver: .mysql).isEmpty)
        #expect(Self.marks("CREATE INDEX i ON t (a) ON [PRIMARY]\nDELETE FROM u", driver: .sqlserver) == ["DELETE"])
        #expect(Self.marks("ALTER TABLE t ADD CONSTRAINT f CHECK (a > 0) ON DELETE FROM u", driver: .sqlserver)
            == ["DELETE"])
    }

    @Test func transactSQLAlterThenDropTableIsMarked() {
        #expect(Self.marks("ALTER TABLE t ADD c int\nDROP TABLE u", driver: .sqlserver) == ["DROP"])
        #expect(Self.marks("ALTER TABLE t ALTER COLUMN c int\nALTER DATABASE d SET READ_ONLY", driver: .sqlserver)
            == ["ALTER"])
        #expect(Self.marks("ALTER ROLE r ADD MEMBER u\nDROP INDEX i ON t", driver: .sqlserver) == ["DROP"])
    }

    @Test func alterActionContinuationsStayOneStatement() {
        #expect(Self.marks("ALTER TABLE t ALTER COLUMN c DROP MASKED", driver: .sqlserver).isEmpty)
        #expect(Self.marks("ALTER ROLE r DROP MEMBER u", driver: .sqlserver).isEmpty)
        #expect(Self.marks("ALTER DATABASE d ADD FILE (NAME = f, FILENAME = 'f.ndf')", driver: .sqlserver).isEmpty)
        #expect(Self.marks("ALTER TABLE t DROP INDEX i, DROP FOREIGN KEY f", driver: .mysql).isEmpty)
        #expect(Self.marks("ALTER TABLE t DROP PRIMARY KEY, ALTER c SET DEFAULT 1", driver: .mysql).isEmpty)
        #expect(Self.marks("ALTER TABLE t ALTER COLUMN c DROP NOT NULL", driver: .postgres).isEmpty)
    }

    /// Where `[` and `]` lex as punctuation, the table name and the column
    /// name before `DROP` are found through the bracket that pairs with
    /// each end; a `]` with no `[` before it names nothing.
    @Test func bracketedNamesAsPunctuationKeepAlterTableActions() {
        for driver in [nil, .postgres, .mysql] as [DriverID?] {
            #expect(Self.marks("ALTER TABLE [s].[t] DROP COLUMN c", driver: driver).isEmpty,
                    "\(String(describing: driver))")
            #expect(Self.marks("ALTER TABLE t ALTER COLUMN [c] DROP NOT NULL", driver: driver).isEmpty,
                    "\(String(describing: driver))")
            #expect(Self.marks("ALTER TABLE t ] DROP NOT NULL", driver: driver) == ["DROP"],
                    "\(String(describing: driver))")
        }
    }

    // MARK: Other engines

    @Test func starterBeforeParenthesisIsNotBoundaryWithoutDriver() {
        #expect(Self.marks("SELECT IF(a, 1, 2)", driver: nil).isEmpty)
        #expect(Self.marks("SELECT REPLACE(a, 'x', 'y'), INSERT(s, 1, 2, 'x') FROM t", driver: nil).isEmpty)
        #expect(Self.marks("SELECT 1 IF (1 = 1) SELECT 2", driver: .sqlserver) == ["IF", "SELECT"])
        for driver in [nil, .mysql] as [DriverID?] {
            #expect(Self.marks("SELECT TRUNCATE(price, 2) FROM t", driver: driver).isEmpty)
        }
    }

    /// Only words that are functions on some engine are let through before
    /// a `(`; `EXEC(` and `EXECUTE(` run dynamic SQL on SQL Server. A
    /// privilege with a column list stays part of its `GRANT` or `REVOKE`.
    @Test func dynamicSQLCallBeforeParenthesisIsBoundaryWithoutDriver() {
        #expect(Self.marks("SELECT 1 EXEC('DROP TABLE t')", driver: nil) == ["EXEC"])
        #expect(Self.marks("SELECT 1 EXECUTE('DROP TABLE t')", driver: nil) == ["EXECUTE"])
        #expect(Self.marks("SELECT 1 EXEC('DROP TABLE t')", driver: .sqlserver) == ["EXEC"])
        for driver in [nil, .mysql, .postgres] as [DriverID?] {
            #expect(Self.marks("GRANT SELECT (a), UPDATE (b) ON t TO u", driver: driver).isEmpty,
                    "\(String(describing: driver))")
            #expect(Self.marks("REVOKE UPDATE (a), INSERT (b) ON t FROM u", driver: driver).isEmpty,
                    "\(String(describing: driver))")
        }
    }

    @Test(arguments: [
        "SELECT * FROM t FOR UPDATE",
        "INSERT INTO t (a) VALUES (1) ON DUPLICATE KEY UPDATE a = 2",
        "INSERT INTO t (a) VALUES (1) ON CONFLICT (a) DO UPDATE SET a = 2",
        "SHOW CREATE TABLE t",
        "EXPLAIN SELECT 1",
        "EXPLAIN ANALYZE DELETE FROM t",
        "CREATE OR REPLACE TABLE t (a int)",
        "SELECT t.delete, u.update FROM t, u",
    ])
    func otherEngineContinuationsAreNotBoundaries(_ sql: String) {
        #expect(Self.marks(sql, driver: nil).isEmpty)
    }

    @Test(arguments: [DriverID.mysql, .postgres, .sqlite, .libsql])
    func otherEnginesMarkButDoNotSplit(_ driver: DriverID) {
        let lexed = SQLLexer.lex("SELECT 1\nDELETE FROM t", driver: driver)
        #expect(lexed.statements.count == 1)
        #expect(lexed.statements[0].transactSQLBoundaries == [2])
        #expect(Self.marks("WITH c AS (SELECT 1) SELECT * FROM c\nDELETE FROM t", driver: driver) == ["DELETE"])
        #expect(Self.marks("EXPLAIN SELECT 1\nDELETE FROM t", driver: driver) == ["DELETE"])
    }

    /// The write behind MySQL's EXPLAIN options, or behind its synonyms
    /// DESCRIBE and DESC, is the statement they explain. PostgreSQL and
    /// SQLite know neither.
    @Test func mysqlExplainOptionsLeadIntoTheirStatement() {
        for prefix in [
            "EXPLAIN", "DESCRIBE", "DESC", "EXPLAIN ANALYZE", "DESC FORMAT=JSON", "EXPLAIN EXTENDED ALL",
            "EXPLAIN FORMAT=JSON INTO @plan", "EXPLAIN FORMAT=JSON INTO @`plan` FOR SCHEMA shop", "DESC FOR DATABASE `shop`",
        ] {
            #expect(Self.marks("\(prefix) DELETE FROM t", driver: .mysql).isEmpty, "\(prefix)")
            #expect(Self.marks("\(prefix) SELECT 1\nDELETE FROM t", driver: .mysql) == ["DELETE"], "\(prefix)")
        }
        #expect(Self.marks("DESC t DELETE FROM t", driver: .mysql) == ["DELETE"])
        for driver in [DriverID.postgres, .sqlite] {
            #expect(Self.marks("DESC DELETE FROM t", driver: driver) == ["DELETE"], "\(driver)")
        }
    }

    @Test func otherEnginesIgnoreReadClauseWords() {
        for driver in [nil, .mysql, .postgres, .sqlite, .libsql] as [DriverID?] {
            #expect(Self.marks("SELECT open, close, fetch FROM prices", driver: driver).isEmpty)
            #expect(Self.marks("SELECT x FROM t ORDER BY x FETCH FIRST 10 ROWS ONLY", driver: driver).isEmpty)
        }
        #expect(Self.marks("INSERT INTO t SET a = 1", driver: .mysql).isEmpty)
    }

    @Test func otherEngineWriteContinuationsAreNotBoundaries() {
        #expect(Self.marks("SELECT * FROM t FOR NO KEY UPDATE", driver: .postgres).isEmpty)
        #expect(Self.marks("INSERT OR REPLACE INTO t VALUES (1)", driver: .sqlite).isEmpty)
        #expect(Self.marks("UPDATE OR REPLACE t SET a = 1", driver: .libsql).isEmpty)
        #expect(Self.marks("CREATE POLICY p ON t FOR DELETE USING (true)", driver: .postgres).isEmpty)
        #expect(Self.marks("ALTER DEFAULT PRIVILEGES IN SCHEMA s GRANT SELECT, INSERT ON TABLES TO u",
                           driver: .postgres).isEmpty)
        #expect(Self.marks("CREATE TEMP TABLE t (a int) ON COMMIT DROP", driver: .postgres).isEmpty)
        #expect(Self.marks("CREATE RULE r AS ON DELETE TO t DO INSTEAD DELETE FROM u", driver: .postgres).isEmpty)
        #expect(Self.marks("SELECT 1 do\nUPDATE t SET a = 1", driver: .sqlserver) == ["UPDATE"])
    }

    // MARK: Engine rules

    @Test func backslashIsEscapeWhenDriverIsMySQL() {
        let sql = #"SELECT 'a\'; DELETE FROM t; --'"#
        let mysql = SQLLexer.lex(sql, driver: .mysql)
        #expect(mysql.statements.count == 1)
        #expect(mysql.statements[0].tokens.map { $0.text(in: sql) } == ["SELECT", #"'a\'; DELETE FROM t; --'"#])
        #expect(mysql.hazards == [.backslash])
        #expect(SQLLexer.lex(sql, driver: .postgres).statements.count == 2)
    }

    @Test func backslashIsHazardWithoutDriver() {
        #expect(SQLLexer.lex(#"SELECT 'a\b'"#, driver: nil).hazards == [.backslash])
        #expect(SQLLexer.lex(#"SELECT 'a\b'"#, driver: .sqlserver).hazards == [.backslash])
        #expect(SQLLexer.lex("SELECT 'a' -- \\ in a comment", driver: nil).hazards.isEmpty)
    }

    @Test func mysqlExecutableCommentIsLexedAsCode() {
        let sql = "/*!40101 SET NAMES utf8 */;"
        let mysql = SQLLexer.lex(sql, driver: .mysql)
        #expect(mysql.statements.count == 1)
        #expect(mysql.statements[0].tokens.first?.kind == .executableComment(version: 40101))
        #expect(mysql.statements[0].tokens.dropFirst().map { $0.text(in: sql) } == ["SET", "NAMES", "utf8", ";"])
        #expect(mysql.hazards == [.executableComment])
        #expect(SQLLexer.lex(sql, driver: .postgres).statements[0].tokens.map { $0.text(in: sql) } == [";"])
        #expect(SQLLexer.lex("/*!80413 SELECT 1 */", driver: .mysql).statements[0].tokens.first?.kind
            == .executableComment(version: 80413))
        #expect(SQLLexer.lex("/*!100101 SELECT 1 */", driver: .mysql).statements[0].tokens.first?.kind
            == .executableComment(version: 100101))
        #expect(Self.marks("SELECT 1 /*!50100 DELETE FROM t */", driver: .mysql) == ["DELETE"])
    }

    /// Fewer than five digits after `/*!` carry no version, and the server
    /// runs the digits and everything after them as code.
    @Test func executableCommentWithoutVersionRunsItsDigits() {
        let sql = "SELECT 1 /*!123 DROP TABLE t */"
        #expect(Self.texts(sql, driver: .mysql) == [["SELECT", "1", "/*!", "123", "DROP", "TABLE", "t"]])
        #expect(SQLLexer.lex(sql, driver: .mysql).statements[0].tokens[2].kind == .executableComment(version: nil))
        #expect(Self.marks(sql, driver: .mysql) == ["DROP"])

        let delete = "DELETE FROM t WHERE id = 1 /*!1 OR */ 1 = 1"
        #expect(Self.texts(delete, driver: .mysql) == [
            ["DELETE", "FROM", "t", "WHERE", "id", "=", "1", "/*!", "1", "OR", "1", "=", "1"],
        ])
        #expect(Self.texts("SELECT /*!a */ 1", driver: .mysql) == [["SELECT", "/*!", "a", "1"]])
    }

    /// A sixth digit belongs to the version only when whitespace follows
    /// it; otherwise the version is five digits and the sixth runs as code.
    @Test func executableCommentVersionTakesSixthDigitBeforeWhitespaceOnly() {
        for separator in [" ", "\t", "\n", "\u{0B}", "\u{0C}", "\r"] {
            let sql = "/*!123456" + separator + "SELECT 1 */"
            let tokens = SQLLexer.lex(sql, driver: .mysql).statements[0].tokens
            #expect(tokens.first?.kind == .executableComment(version: 123456))
            #expect(tokens.first?.text(in: sql) == "/*!123456")
        }
        let closed = "/*!123456*/ SELECT 1"
        #expect(Self.texts(closed, driver: .mysql) == [["/*!12345", "6", "SELECT", "1"]])
        #expect(SQLLexer.lex(closed, driver: .mysql).statements[0].tokens.first?.kind
            == .executableComment(version: 12345))
        let operand = "/*!123456+1 */"
        #expect(Self.texts(operand, driver: .mysql) == [["/*!12345", "6", "+", "1"]])
        let atEnd = "/*!123456"
        #expect(Self.texts(atEnd, driver: .mysql) == [["/*!12345", "6"]])
        let sevenDigits = "/*!1234567 SELECT 1 */"
        #expect(Self.texts(sevenDigits, driver: .mysql) == [["/*!12345", "67", "SELECT", "1"]])
    }

    /// MariaDB runs `/*M!` with a capital `M` only, and takes a sixth
    /// version digit whatever follows it; `/*m!` is a plain comment to both
    /// servers.
    @Test func mariaDBExecutableCommentFollowsMariaDBRule() {
        #expect(Self.texts("SELECT 1 /*M!100000 DROP TABLE t */", driver: .mysql) == [
            ["SELECT", "1", "/*M!100000", "DROP", "TABLE", "t"],
        ])
        #expect(Self.texts("SELECT 1 /*m!100000 DROP TABLE t */", driver: .mysql) == [["SELECT", "1"]])
        let sixDigits = "/*M!123456*/ SELECT 1"
        #expect(Self.texts(sixDigits, driver: .mysql) == [["/*M!123456", "SELECT", "1"]])
        #expect(SQLLexer.lex(sixDigits, driver: .mysql).statements[0].tokens.first?.kind
            == .executableComment(version: 123456))
        #expect(Self.texts("/*M!12 DROP TABLE t */", driver: .mysql) == [["/*M!", "12", "DROP", "TABLE", "t"]])
    }

    @Test func stringTokenRangeReturnsLiteralContent() {
        let sql = #"SELECT 'it''s', E'a\'b', "c""d", `e`"#
        let postgres = SQLLexer.lex(sql, driver: .postgres).statements[0].tokens
        #expect(postgres.map { $0.text(in: sql) } == ["SELECT", "'it''s'", ",", #"E'a\'b'"#, ",", #""c""d""#, ",", "`e`"])
        #expect(postgres.map(\.kind) == [
            .word, .string, .punctuation(","), .string, .punctuation(","), .quotedIdentifier,
            .punctuation(","), .quotedIdentifier,
        ])
        let mysql = SQLLexer.lex(#"SELECT "x""#, driver: .mysql).statements[0].tokens
        #expect(mysql.last?.kind == .string)
        let sqlServer = "SELECT [a]]b], N'é'"
        #expect(SQLLexer.lex(sqlServer, driver: .sqlserver).statements[0].tokens.map { $0.text(in: sqlServer) }
            == ["SELECT", "[a]]b]", ",", "N", "'é'"])
    }

    // MARK: Cost

    @Test func linearScanOnLongDollarTag() {
        let tag = String(repeating: "a", count: 1_000)
        let decoy = "$" + String(repeating: "a", count: 999) + "b"
        let sql = "SELECT $" + tag + "$" + String(repeating: decoy, count: 50) + "$" + tag + "$"
        for driver in [nil, .postgres] as [DriverID?] {
            let lexed = SQLLexer.lex(sql, driver: driver)
            #expect(lexed.statements[0].tokens.count == 2)
            #expect(SQLLexer.scalarReads(sql, driver: driver) <= 5 * sql.unicodeScalars.count)
        }
    }

    /// Long text of the shape each lexer loop scans, read under every
    /// engine's rules. Every read of the text is counted where it happens,
    /// so a loop that rescans what it already read raises the count however
    /// it is written.
    static let longTexts: [String] = {
        var texts: [String] = []
        texts.append("SELECT x" + String(repeating: "::a", count: 3_000) + " FROM t")
        texts.append("SELECT " + String(repeating: "@a::", count: 3_000) + "b FROM t")
        texts.append("SELECT " + String(repeating: "[a]", count: 3_000) + " FROM t")
        texts.append("SELECT " + String(repeating: "[a", count: 3_000) + " FROM t")
        texts.append("SELECT 1 " + String(repeating: "/* c */ -- d\n", count: 1_000))
        texts.append("SELECT " + String(repeating: "'a''b', ", count: 1_000) + "1")
        texts.append("SELECT " + String(repeating: "f(", count: 1_000) + "1" + String(repeating: ")", count: 1_000))
        texts.append("SELECT " + String(repeating: "1234567890 + ", count: 1_000) + "1")
        texts.append("SELECT " + String(repeating: "$a", count: 3_000))
        texts.append("SELECT " + String(repeating: "/*!50100 1 */ ", count: 1_000))
        texts.append(String(repeating: "SELECT 1 DELETE FROM t ", count: 1_000))
        texts.append("ALTER TABLE t " + String(repeating: "DROP COLUMN c, ", count: 1_000) + "DROP COLUMN d")
        return texts
    }()

    @Test(arguments: longTexts)
    func linearScanForEveryDriver(_ text: String) {
        for driver in [nil, .postgres, .mysql, .sqlite, .sqlserver] as [DriverID?] {
            #expect(SQLLexer.scalarReads(text, driver: driver) <= 5 * text.unicodeScalars.count,
                    "\(String(describing: driver))")
        }
    }

    /// Long text of the shape each boundary lookup walks: a bracketed
    /// name's other end, a common table expression's column list, and the
    /// name before `DROP` in `ALTER TABLE`. A `DROP` after a `]` with no
    /// `[` before it once walked back to the start of the statement.
    static let longBoundaryTexts: [String] = {
        var texts: [String] = longTexts
        texts.append(String(repeating: "ALTER TABLE t ] DROP x ", count: 1_000))
        texts.append(String(repeating: "ALTER TABLE t ALTER COLUMN [c] DROP MASKED ", count: 1_000))
        texts.append(String(repeating: "ALTER TABLE [s].[t] ADD c int ", count: 1_000))
        texts.append(String(repeating: "WITH c (a, b) AS (SELECT 1, 2) SELECT * FROM c ", count: 1_000))
        texts.append("WITH c (" + String(repeating: "a, ", count: 3_000) + "b) AS (SELECT 1) SELECT 1")
        return texts
    }()

    @Test(arguments: longBoundaryTexts)
    func linearBoundaryScanForEveryDriver(_ text: String) {
        for driver in [nil, .postgres, .mysql, .sqlite, .sqlserver] as [DriverID?] {
            for statement in SQLLexer.lex(text, driver: driver).statements {
                let scanner = StatementBoundaryScanner(tokens: statement.tokens, source: text, driver: driver)
                #expect(scanner.boundaries() == statement.transactSQLBoundaries)
                #expect(scanner.tokenLookups <= 40 * statement.tokens.count, "\(String(describing: driver))")
            }
        }
    }
}
