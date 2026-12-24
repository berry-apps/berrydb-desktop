import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// Counting back from the text a server got to the words of the user.
@Suite("Place of an error in a statement")
struct StatementPlaceTests {
    private func marked(
        _ place: ErrorPlace, in sent: String? = nil, of statement: String, driver: DriverID = .postgres
    ) -> [String] {
        guard let found = StatementPlace(place, in: sent ?? statement, of: statement, driver: driver) else { return [] }
        let words = (statement as NSString).substring(with: found.range)
        var result = [found.isLine ? "line of \(words)" : words]
        if let addition = found.addition { result.append(addition) }
        return result
    }

    /// A letter of two scalars, one of four bytes and a line end of two
    /// characters stand before the word.
    @Test func eachWayToCountFindsTheWord() {
        let statement = "SELECT 'e\u{301}😀',\r\n nmae"
        let before = "SELECT 'e\u{301}😀',\r\n "
        #expect(marked(.scalar(before.unicodeScalars.count + 1), of: statement) == ["nmae"])
        #expect(marked(.utf8(before.utf8.count), of: statement) == ["nmae"])
        #expect(marked(.name("NMAE"), of: statement) == ["nmae"])
    }

    @Test(arguments: [
        ("SELECT c.nmae FROM c", 8, "c.nmae"),
        ("SELECT \"a b\".\"c\" FROM c", 8, "\"a b\".\"c\""),
        ("SELECT c. FROM c", 11, "FROM"),
        ("SELECT 1 <> 'a'", 10, "<>"),
        ("SELECT a,, b", 10, ","),
        ("SELECT 1 +", 10, "+"),
        ("SELECT 'open\nto the end", 8, "'open\nto the end"),
    ])
    func theWholeTokenIsMarked(statement: String, place: Int, word: String) {
        #expect(marked(.scalar(place), of: statement) == [word])
    }

    @Test func whatTheAppAddedIsNotTheUsersWord() {
        let statement = "SELECT * FROM t WHERE -- later\n;"
        let sent = "SELECT * FROM t WHERE -- later LIMIT 1000;"
        #expect(marked(.utf8(31), in: sent, of: statement) == ["WHERE", "LIMIT 1000"])
        #expect(marked(.scalar(sent.count + 1), in: sent, of: statement) == ["WHERE", "LIMIT 1000"])
        #expect(marked(.scalar(9), in: "EXPLAIN SELCT 1", of: "SELCT 1") == ["SELCT"])
        #expect(marked(.scalar(16), in: "EXPLAIN SELCT 1", of: "SELCT 1") == ["1"])
    }

    @Test func aPlaceThatDoesNotFitIsNone() {
        let statement = "SELECT /* c */ 1"
        for place in [ErrorPlace.scalar(0), .scalar(2), .scalar(10), .scalar(18), .utf8(-1), .utf8(17)] {
            #expect(marked(place, of: statement).isEmpty, "\(place)")
        }
        #expect(marked(.scalar(1), in: "EXPLAIN SELECT 1", of: "SELECT 1").isEmpty)
        #expect(marked(.scalar(1), in: "SELECT 2", of: "SELECT 1").isEmpty)
        #expect(marked(.scalar(1), of: "-- nothing").isEmpty)
    }

    /// MySQL and MariaDB send the text from the place on, of which they cut
    /// the end.
    @Test(arguments: [
        ("SELECT 1\nFROM t WHER a = ')'", "WHER a = ')'", 2, ["WHER"]),
        ("SELECT ((1)", ")", 1, [")"]),
        ("SELECT 1 +\n;", "", 1, ["+"]),
        ("INSERT INTO t VALUES (1,,\n 2, 'é')", ",\n 2, '\u{FFFD}", 1, [","]),
        // Written twice in the line, so only the line is known.
        ("a FROM x,\n b FROM y, b FROM y, c", "FROM y", 2, ["line of b"]),
        ("SELECT 1", "nothing of it", 4, []),
    ])
    func theRestOfTheTextLeadsToTheWord(statement: String, rest: String, line: Int, expected: [String]) {
        #expect(marked(.rest(rest, line: line), of: statement, driver: .mysql) == expected)
    }

    @Test func theRestCanBeWhatTheAppAdded() {
        #expect(marked(.rest("LIMIT 1000", line: 1), in: "SELECT * FROM t WHERE LIMIT 1000", of: "SELECT * FROM t WHERE", driver: .mysql)
            == ["WHERE", "LIMIT 1000"])
    }

    /// SQL Server names a token or a name with its line.
    @Test func aWordIsLookedForInItsLine() {
        let statement = "SELECT id,\n  nmae,, id\nFROM people"
        #expect(marked(.word("FROM", line: 3), of: statement, driver: .sqlserver) == ["FROM"])
        #expect(marked(.word("from", line: 3), of: statement, driver: .sqlserver) == ["FROM"])
        #expect(marked(.word(",", line: 2), of: statement, driver: .sqlserver) == ["line of nmae"])
        #expect(marked(.word("people", line: 1), of: statement, driver: .sqlserver) == ["line of SELECT"])
        #expect(marked(.name("nmae", line: 1), of: statement, driver: .sqlserver) == ["nmae"])
        #expect(marked(.name("id", line: 1), of: statement, driver: .sqlserver) == ["line of SELECT"])
        #expect(marked(.word("", line: 9), of: statement, driver: .sqlserver).isEmpty)
        let sent = "SELECT * FROM t WHERE ORDER BY (SELECT NULL) OFFSET 0 ROWS"
        #expect(marked(.word("ORDER", line: 1), in: sent, of: "SELECT * FROM t WHERE", driver: .sqlserver)
            == ["WHERE", "ORDER BY (SELECT NULL) OFFSET 0 ROWS"])
        #expect(marked(.word(")", line: 1), in: "SELECT 1 WHERE ) ORDER BY (SELECT NULL) OFFSET 0 ROWS", of: "SELECT 1 WHERE )", driver: .sqlserver)
            == [")"])
    }

    /// The user's own limit is right, and the one behind it is not.
    @Test func aSecondLimitIsTheOneTheAppAdded() {
        let statement = "SELECT * FROM t ORDER BY id OFFSET 5 ROWS FETCH NEXT 5 ROWS ONLY", limit = "OFFSET 0 ROWS FETCH NEXT 1000 ROWS ONLY"
        #expect(marked(.word("OFFSET", line: 1), in: statement + " " + limit, of: statement, driver: .sqlserver) == ["ONLY", limit])
    }

    /// The limit begins with a word the user can have written too. An `offset`
    /// can be a column, and `FORCE ORDER` is right.
    @Test(arguments: [
        ("SELECT id, order FROM items", "ORDER", ["order"]), ("SELECT * FROM t WHERE order = 5", "ORDER", ["order"]),
        ("SELECT * FROM order", "ORDER", ["order"]),
        ("SELECT id FROM t ORDER  BY id,", "ORDER", [",", "ORDER BY (SELECT NULL) OFFSET 0 ROWS FETCH NEXT 1000 ROWS ONLY"]),
        ("SELECT * FROM t OPTION (FORCE ORDER)", "ORDER", ["line of SELECT"]),
        ("SELECT order, order FROM t", "ORDER", ["line of SELECT"]),
        ("SELECT offset FROM t ORDER BY", "OFFSET", ["line of SELECT"]), ("SELECT 0 FROM t ORDER BY", "0", ["line of SELECT"]),
    ])
    func aWordOfTheLimitCanBeTheUsers(statement: String, word: String, expected: [String]) {
        let limit = (word == "ORDER" ? " ORDER BY (SELECT NULL)" : "") + " OFFSET 0 ROWS FETCH NEXT 1000 ROWS ONLY"
        #expect(marked(.word(word, line: 1), in: statement + limit, of: statement, driver: .sqlserver) == expected)
    }

    /// The place is in the text that runs, not in the one that runs it.
    @Test(arguments: [
        ("DECLARE @s nvarchar(99) = N'SELCT 1';\nEXEC (@s)", .word("1", line: 1), .sqlserver),
        ("sp_executesql N'SELECT nmae'", .name("nmae", line: 1), .sqlserver),
        ("CALL p()", .rest("", line: 1), .mysql), ("EXECUTE made", .rest("", line: 1), .mysql),
    ] as [(String, ErrorPlace, DriverID)])
    func aStatementThatRunsATextHasNoPlace(statement: String, place: ErrorPlace, driver: DriverID) {
        #expect(marked(place, of: statement, driver: driver).isEmpty)
    }

    /// What a procedure will run does not run when it is created.
    @Test func aStatementThatCreatesAProcedureHasAPlace() {
        #expect(marked(.rest("SELCT 1; END", line: 1), of: "CREATE PROCEDURE p() BEGIN CALL log_it(); SELCT 1; END", driver: .mysql) == ["SELCT"])
        #expect(marked(.word("FORM", line: 2), of: "CREATE OR ALTER PROC p AS EXEC (N'x')\nSELECT 1 FORM t", driver: .sqlserver) == ["FORM"])
        #expect(marked(.word("1", line: 1), of: "CREATE TABLE #t (id int)\nEXEC (@s)", driver: .sqlserver).isEmpty)
    }

    @Test(arguments: [
        ("SELECT custmers.id FROM custmers", "custmers", ["custmers"]),
        ("SELECT * FROM shop.custmers", "custmers", ["shop.custmers"]),
        ("SELECT * FROM `custmers`", "shop.custmers", ["`custmers`"]),
        ("SELECT 'custmers' FROM a.custmers", "shop.custmers", []),
        ("SELECT nmae FROM t ORDER BY nmae", "nmae", []),
        ("SELECT nmaes FROM t", "nmae", []),
    ])
    func aNameIsMarkedWhereItIsWrittenOnce(statement: String, name: String, expected: [String]) {
        #expect(marked(.name(name), of: statement, driver: .mysql) == expected)
    }
}
