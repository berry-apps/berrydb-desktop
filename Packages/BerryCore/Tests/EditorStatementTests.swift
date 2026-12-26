import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

private let bodyEngines: [DriverID] = [.postgres, .mysql, .sqlite, .sqlserver]

/// How the editor cuts a text into the statements it sends.
@Suite("Statements of an editor")
struct EditorStatementTests {
    private func split(_ script: String, _ driver: DriverID?) throws -> [String] {
        try StatementSplitter.split(script, driver: driver).map(\.sql)
    }

    // MARK: What stays as it was

    /// Every part stands between two `;`, comments before it included, and
    /// keeps the place it has in the text: a server counts the position of an
    /// error from the start of what it was sent.
    @Test(arguments: [
        ["SELECT 1", "SELECT 2"],
        ["-- note\nSELECT 1", "/*+ SeqScan(t) */ SELECT 2 -- tail\n, 3", "SELECT 3"],
        ["SELECT 'a;b'", "SELECT 'it''s;ok'", "SELECT \"c;1\" FROM t"],
        ["SELECT 'tiếng Việt; 😀'", "-- chú thích 😀\nSELECT 'x'", "SELECT 2"],
        ["SELECT 1", "SELECT 'not closed"],
        ["WITH x AS (SELECT 1 a) SELECT * FROM x", "UPDATE t SET a = CASE WHEN a = 1 THEN 2 END"],
    ])
    func aScriptWithoutRoutinesIsCutAtEachSemicolon(parts: [String]) throws {
        for separator in [";", " ;\r\n\r\n", ";\n;; \u{A0}"] {
            let script = "\n" + parts.joined(separator: separator)
            for driver in bodyEngines.map(Optional.some) + [.dynamodb, .libsql, nil] {
                let statements = try StatementSplitter.split(script, driver: driver)
                #expect(statements.map(\.sql) == parts)
                #expect(statements.map { (script as NSString).substring(with: $0.range) } == parts)
            }
        }
    }

    /// Each of these gives its own result, and the editor shows one result
    /// for each text it sends.
    @Test(arguments: [
        ["SELECT @@VERSION", "SELECT name FROM sys.tables", "SELECT @@ROWCOUNT"],
        ["EXEC sp_help @objname = 't'", "WAITFOR DELAY '0:0:1'", "sp_who", "[dbo].[p] 1", "SELECT 2"],
        ["IF OBJECT_ID('t') IS NOT NULL DROP TABLE t", "CREATE TABLE t (a int)", "IF 1 = 1 SELECT 1", "SELECT 2"],
        ["DECLARE @id int = 5\nSELECT * FROM a WHERE id = @id", "SELECT * FROM b"],
        ["BEGIN TRAN", "UPDATE t SET a = 1", "COMMIT", "SELECT 1"],
        ["DECLARE c CURSOR FOR SELECT 1", "OPEN c", "FETCH NEXT FROM c", "CLOSE c"],
        ["RAISERROR('x', 16, 1)", "DELETE FROM a"],
        ["DROP PROCEDURE IF EXISTS p", "CREATE PROCEDURE p AS SELECT 1"],
        ["CREATE VIEW v AS SELECT CASE WHEN 1 = 1 THEN 1 END AS a", "SELECT * FROM v", "DROP VIEW v"],
        ["CREATE FUNCTION f() RETURNS int AS BEGIN RETURN 1 END", "SELECT dbo.f()"],
        ["CREATE FUNCTION f() RETURNS TABLE AS RETURN (SELECT 1 AS a)", "SELECT * FROM f()"],
        ["GRANT CREATE PROCEDURE TO bob", "SELECT 1"],
    ])
    func statementsOfSQLServerThatStandAloneAreSentAlone(parts: [String]) throws {
        #expect(try split(parts.joined(separator: ";\n") + ";", .sqlserver) == parts)
    }

    @Test func aLongBatchIsCutLikeAShortOne() throws {
        let row = "INSERT INTO t VALUES (N'\(String(repeating: "x", count: 1000))')"
        let script = String(repeating: row + ";\n", count: 1500)
        #expect(try split(script + "SELECT SCOPE_IDENTITY()", .sqlserver).count == 1500)
        #expect(try split(script + "CREATE PROCEDURE p AS SELECT 1; DELETE FROM t;", .sqlserver).count == 1501)
    }

    /// Under NO_BACKSLASH_ESCAPES, which the text alone shows: read with
    /// escapes, its last string has no end.
    @Test func aBackslashThatEndsAStringIsNoEscape() throws {
        let parts = [#"SELECT 'C:\'"#, "SELECT 2", #"SELECT 'D:\'"#]
        for driver in bodyEngines + [.dynamodb] {
            #expect(try split(parts.joined(separator: "; "), driver) == parts)
        }
        let escaped = [#"SELECT 'it\'s; one'"#, #"SELECT "a\"; b""#]
        #expect(try split(escaped.joined(separator: "; "), .mysql) == escaped)
    }

    // MARK: Routines

    @Test func aBodyOfSQLServerGoesToTheEndOfItsBatch() throws {
        let script = """
            SELECT 1;
            CREATE OR ALTER TRIGGER t ON a AFTER INSERT AS
            BEGIN DECLARE @n int = 1; DELETE FROM b; END;
            DELETE FROM c;
              go -- next
            CREATE FUNCTION f(@a int) RETURNS int AS BEGIN DECLARE @x int; SET @x = @a; RETURN @x; END;
            SELECT dbo.f(1);
            GO 1
            SELECT 2
            """
        #expect(try split(script, .sqlserver) == [
            "SELECT 1",
            "CREATE OR ALTER TRIGGER t ON a AFTER INSERT AS\nBEGIN DECLARE @n int = 1; DELETE FROM b; END;\nDELETE FROM c;",
            "CREATE FUNCTION f(@a int) RETURNS int AS BEGIN DECLARE @x int; SET @x = @a; RETURN @x; END;",
            "SELECT dbo.f(1)", "SELECT 2",
        ])
    }

    @Test(arguments: [
        ("DECLARE @a_name_longer_than_a_keyword int = 1; SELECT 2; SELECT @a_name_longer_than_a_keyword;", 1),
        ("SELECT 0; IF 1 = 0 BEGIN DELETE FROM a; DELETE FROM b; END; SELECT 1", 3),
        ("IF 1 = 1 SELECT 1; ELSE DELETE FROM a; SELECT 3", 2),
        ("BEGIN TRY DELETE FROM a; END TRY BEGIN CATCH THROW; END CATCH; SELECT 1", 2),
        ("INSERT INTO a VALUES (1); SELECT SCOPE_IDENTITY(); SELECT 1", 2),
        ("SELECT 1; IF 1 = 1 RETURN; DELETE FROM a; DELETE FROM b", 2),
        ("again: SELECT 1; GOTO again; DELETE FROM a", 1),
        ("DECLARE c CURSOR LOCAL FOR SELECT 1; OPEN c; FETCH NEXT FROM c", 1),
        ("BEGIN; DELETE FROM a; END", 1),
        ("IF 1 = 0 BEGIN END CONVERSATION @@SPID; DELETE FROM a; END; SELECT 1", 2),
        ("END CONVERSATION 'x'; SELECT 1; SELECT 2", 3),
    ])
    func statementsOfSQLServerThatNeedEachOtherStayTogether(script: String, count: Int) throws {
        #expect(try split(script, .sqlserver).count == count)
    }

    @Test func routinesOfTheOtherEnginesAreWhole() throws {
        let trigger = "CREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b; SELECT CASE WHEN 1 THEN 2 END; END"
        #expect(try split("SELECT 1;\n\(trigger);\nSELECT 2", .sqlite) == ["SELECT 1", trigger, "SELECT 2"])
        #expect(try split("SELECT 1;\n\(trigger);\nSELECT 2", .libsql) == ["SELECT 1", trigger, "SELECT 2"])
        let function = "CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT 1; SELECT 2; END"
        #expect(try split("\(function); SELECT 2", .postgres) == [function, "SELECT 2"])
        let procedure = "CREATE PROCEDURE p() BEGIN DELETE FROM b; END"
        #expect(try split("-- a\ndelimiter $$\n-- b\n\(procedure)$$\nDELIMITER ;\nSELECT 1; SELECT 2", .mysql)
            == ["-- b\n\(procedure)", "SELECT 1", "SELECT 2"])
        // Nothing in an empty body can run.
        #expect(try split("CREATE PROCEDURE p() BEGIN END; SELECT 1", .mysql).count == 2)
        #expect(throws: SQLStreamError.unmarkedBody(lineNumber: 1)) {
            try split("CREATE PROCEDURE p() BEGIN BEGIN END; DELETE FROM a; END", .mysql)
        }
    }

    // MARK: Refusals

    @Test(arguments: [
        ("SELECT 1;\nCREATE PROCEDURE p() BEGIN DELETE FROM b; END;", DriverID.mysql, SQLStreamError.unmarkedBody(lineNumber: 2)),
        ("DELIMITER //\nCREATE PROCEDURE p() BEGIN DELETE FROM b; END\nDELIMITER ;", .mysql, .delimiterInsideStatement(lineNumber: 3)),
        ("SELECT 1;\nDELIMITER\n", .mysql, .delimiterWithoutString(lineNumber: 2)),
        ("SELECT 1\nGO 0", .sqlserver, .batchCount("0", lineNumber: 2)),
        ("SELECT 1\nGO;", .sqlserver, .batchSeparatorLine(lineNumber: 2)),
        ("SELECT 1;\nCREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b; END;", .postgres, .unmarkedBody(lineNumber: 2)),
        ("\\d t", .postgres, .psqlCommand("d", lineNumber: 1)),
    ])
    func whatCannotBeCutIsRefused(script: String, driver: DriverID, reason: SQLStreamError) throws {
        #expect(throws: reason) { try split(script, driver) }
        #expect(throws: reason) { try StatementSplitter.statement(at: script.utf16.count, in: script, driver: driver) }
        // The line is one of the whole text, also for a selection.
        let above = "SELECT 0;\n"
        let shifted = NSRange(location: above.utf16.count, length: script.utf16.count)
        let error = #expect(throws: SQLStreamError.self) {
            try StatementSplitter.split(selection: shifted, of: above + script, driver: driver)
        }
        #expect(error != reason)
    }

    @Test(arguments: [DriverID.sqlite, .mysql])
    func aStatementOfASelectionKeepsItsPlaceInTheScript(driver: DriverID) throws {
        let script = "SELECT 'é😀'; SELECT 2;\n SELECT 3; SELECT 4"
        let selection = (script as NSString).range(of: "2;\n SELECT 3; SELECT")
        let found = try StatementSplitter.split(selection: selection, of: script, driver: driver)
        #expect(found.map(\.sql) == ["2", "SELECT 3", "SELECT"])
        #expect(found.map { (script as NSString).substring(with: $0.range) } == found.map(\.sql))
    }

    @Test func aColumnNamedDelimiterIsNoCommand() throws {
        let script = "SELECT a AS\ndelimiter FROM t; SELECT b,\ndelimiter , c,\ndelimiter\nFROM t"
        #expect(try split(script, .mysql).count == 2)
    }

    @Test func aStatementBeforeTheRefusedOneCanBeTaken() throws {
        let script = "SELECT 1;\n\nCREATE PROCEDURE p() BEGIN DELETE FROM b; END;"
        for cursor in [0, 8, 9, 10] {
            #expect(try StatementSplitter.statement(at: cursor, in: script, driver: .mysql)?.sql == "SELECT 1")
        }
        #expect(throws: SQLStreamError.self) { try StatementSplitter.statement(at: 14, in: script, driver: .mysql) }
    }

    /// The batch before a refused `GO` line is whole, so Explain and the
    /// assistant can take a statement of it.
    @Test(arguments: ["GO 10001", "GO;"])
    func aStatementBeforeARefusedBatchSeparatorCanBeTaken(line: String) throws {
        let script = "SELECT 1;\nINSERT INTO a VALUES (1);\n\(line)\nSELECT 2;"
        #expect(try StatementSplitter.statement(at: 3, in: script, driver: .sqlserver)?.sql == "SELECT 1")
        #expect(try StatementSplitter.statement(at: 14, in: script, driver: .sqlserver)?.sql == "INSERT INTO a VALUES (1)")
        #expect(throws: SQLStreamError.self) {
            try StatementSplitter.statement(at: script.utf16.count, in: script, driver: .sqlserver)
        }
        #expect(throws: SQLStreamError.self) { try split(script, .sqlserver) }
    }

    /// Each round runs the statements of the batch in their order.
    @Test func aCountAfterGoRepeatsTheBatch() throws {
        let script = "SELECT 'đ';\nGO\nINSERT INTO a VALUES (1);\nSELECT 2\nGO 3\nSELECT 3"
        let found = try StatementSplitter.split(script, driver: .sqlserver)
        let round = ["INSERT INTO a VALUES (1)", "SELECT 2"]
        let expected: [[String]] = [["SELECT 'đ'"], round, round, round, ["SELECT 3"]]
        #expect(found.map(\.sql) == Array(expected.joined()))
        #expect(found.map(\.repeats) == [1, 3, 3, 3, 3, 3, 3, 1])
        #expect(found.allSatisfy { (script as NSString).substring(with: $0.range) == $0.sql })
        let selection = (script as NSString).range(of: "SELECT 2\nGO 3")
        #expect(try StatementSplitter.split(selection: selection, of: script, driver: .sqlserver).map(\.repeats) == [3, 3, 3])
        #expect(try StatementSplitter.statement(at: selection.location, in: script, driver: .sqlserver)?.sql == "SELECT 2")
    }

    /// The panel and the mark beside the editor read the text after each pause
    /// in typing, and run nothing of it.
    @Test func aRepeatedBatchIsReadOnceWhereNothingRuns() throws {
        let script = "SELECT 1;\nSELECT 2\nGO 10000\nSELECT 3"
        let found = try StatementSplitter.split(script, driver: .sqlserver, listsRounds: false)
        #expect(found.map(\.sql) == ["SELECT 1", "SELECT 2", "SELECT 3"])
        #expect(found.map(\.repeats) == [10_000, 10_000, 1])
    }

    /// The count alone does not say how much there is to run.
    @Test func theRoundsOfABatchHaveALimitTogether() throws {
        let batch = String(repeating: "SELECT 1;\n", count: 101)
        let refusal = SQLStreamError.batchCount("10000", lineNumber: 102)
        for listsRounds in [true, false] {
            #expect(throws: refusal) {
                try StatementSplitter.split(batch + "GO 10000\nSELECT 2", driver: .sqlserver, listsRounds: listsRounds)
            }
        }
        #expect(try StatementSplitter.statement(at: 3, in: batch + "GO 10000", driver: .sqlserver)?.sql == "SELECT 1")
        #expect(try StatementSplitter.split(batch + "GO 9900", driver: .sqlserver, listsRounds: false).count == 101)
    }

    /// Explain takes one statement only, and the assistant asks for the one
    /// at the caret. Others of its batch are sent with it only where they are
    /// one statement for the server.
    @Test(arguments: [
        ("RETURN; SELECT |1; DELETE FROM a", "SELECT 1"),
        ("again: SELECT |1; GOTO again; DELETE FROM a", "again: SELECT 1"),
        ("INSERT INTO |a VALUES (1); SELECT SCOPE_IDENTITY()", "INSERT INTO a VALUES (1)"),
        ("DECLARE @id int = 5; DELETE FROM a; SELECT |@id; DELETE FROM b WHERE id = @id", "SELECT @id"),
        ("SELECT 0; IF 1 = 1 BEGIN SELECT |1; SELECT 2; END; SELECT 3", "IF 1 = 1 BEGIN SELECT 1; SELECT 2; END;"),
        ("IF 1 = 1 SELECT 1; ELSE SELECT |2; SELECT 3", "IF 1 = 1 SELECT 1; ELSE SELECT 2;"),
        ("CREATE PROCEDURE p AS SELECT |1; SELECT 2;", "CREATE PROCEDURE p AS SELECT 1; SELECT 2;"),
    ])
    func theCaretInABatchMeansOneStatement(marked: String, expected: String) throws {
        let cursor = (marked as NSString).range(of: "|").location
        let script = marked.replacingOccurrences(of: "|", with: "")
        #expect(try StatementSplitter.statement(at: cursor, in: script, driver: .sqlserver)?.sql == expected)
    }

    // MARK: Completion

    @Test(arguments: [
        ("CREATE PROCEDURE p AS SELECT 1; SELECT | FROM b; SELECT 2;\nGO\nSELECT 3", DriverID.sqlserver, "SELECT  FROM b"),
        ("SELECT 1\nGO\nSELECT | FROM b", .sqlserver, "SELECT  FROM b"),
        ("DELIMITER //\nCREATE PROCEDURE p() BEGIN SELECT 1; SELECT | FROM b; END //", .mysql, "SELECT  FROM b"),
        ("CREATE PROCEDURE p() BEGIN SELECT 1; SELECT | FROM b; END", .mysql, "SELECT  FROM b"),
        ("CREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b; SELECT | FROM b; END;", .sqlite, "SELECT  FROM b"),
    ])
    func completionReadsTheStatementInsideABody(marked: String, driver: DriverID, expected: String) {
        let cursor = (marked as NSString).range(of: "|").location
        let script = marked.replacingOccurrences(of: "|", with: "")
        #expect(StatementSplitter.statementBeingTyped(at: cursor, in: script, driver: driver)?.sql == expected)
    }

    /// The text before the cursor is longer than what is read at a time, and
    /// takes more bytes than UTF-16 units.
    @Test func completionFindsTheStatementFarIntoTheText() {
        let line = "SELECT 'Nguyễn Văn 😀';\n"
        let script = String(repeating: line, count: 9000)
        for number in [0, 2600, 8999] {
            let start = number * line.utf16.count
            let found = StatementSplitter.statementBeingTyped(at: start + 8, in: script, driver: .postgres)
            #expect(found?.range.location == start)
        }
    }

    // MARK: Format

    /// Format keeps the lines a client reads, so what runs after it is what
    /// ran before, laid out again.
    @Test(arguments: [
        ("select 1\ngo\nselect 2;delete from t where a=1\nGO -- c\nselect 3\n  go 1\nselect 4", DriverID.sqlserver),
        ("create procedure p as select 1;delete from t where a=1;\ngo\nselect 2", .sqlserver),
        ("delimiter //\ncreate procedure p() begin delete from b;delete from c; end //\ndelimiter ;\nselect 1;select 2", .mysql),
        ("create trigger t after insert on a begin delete from b;delete from c; end;select 1", .sqlite),
    ])
    func theFormattedTextHoldsTheSameStatements(script: String, driver: DriverID) throws {
        guard case .formatted(let formatted, _) = SQLFormatter.format(script, driver: driver) else {
            Issue.record("Not formatted")
            return
        }
        func words(_ text: String) throws -> [[String]] {
            try split(text, driver).map { statement in
                SQLLexer.lex(statement, driver: driver).statements.flatMap(\.tokens).map { $0.text(in: statement).lowercased() }
            }
        }
        let before = try words(script)
        #expect(try words(formatted) == before)
        #expect(!before.joined().contains("go"))
        #expect(!before.joined().contains("delimiter"))
    }

    /// The reader takes a DELIMITER command after a statement on the same
    /// line, as the mysql client does. Format does not, and leaves the text.
    @Test func aDelimiterCommandAfterAStatementIsNotSent() throws {
        let script = "select 1; delimiter //\ncreate procedure p() begin delete from b; end //"
        #expect(try split(script, .mysql) == ["select 1", "create procedure p() begin delete from b; end"])
        if case .formatted(let text, _) = SQLFormatter.format(script, driver: .mysql) {
            Issue.record("Formatted to \(text)")
        }
    }
}
