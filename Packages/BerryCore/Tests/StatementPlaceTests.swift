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
        return [(statement as NSString).substring(with: found.range)] + [found.addition].compactMap(\.self)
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
