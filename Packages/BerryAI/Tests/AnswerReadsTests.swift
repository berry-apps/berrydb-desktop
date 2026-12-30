import BerryDriverKit
import Foundation
import Testing

@testable import BerryAI

/// What is noted of the calls of tools for an answer.
@Suite("What was read for an answer")
struct AnswerReadsTests {
    private let began = Date(timeIntervalSince1970: 1_770_000_000)

    private func add(
        _ outcome: ToolOutcome?, of tool: String = "run_sql", text: String? = "SELECT id FROM orders",
        driver: DriverID? = .postgres
    ) -> AnswerReads {
        var reads = AnswerReads()
        reads.add(tool, outcome, text: text, began: began, driver: driver)
        return reads
    }

    private func result(rows: Int, _ more: [String: Any] = [:]) -> [String: Any] {
        let result: [String: Any] = [
            "columns": ["id"], "rows": Array(repeating: ["secret value"], count: rows), "truncated": false,
        ]
        return result.merging(more) { $1 }
    }

    /// Of a statement that gave no rows, for which no columns are named.
    private func empty(rowsAffected: Int?) -> [String: Any] {
        var result: [String: Any] = ["columns": [String](), "rows": [[String]](), "truncated": false]
        result["rows_affected"] = rowsAffected
        return result
    }

    private func ok(_ result: [String: Any]) throws -> ToolOutcome {
        .ok(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
    }

    // MARK: - Rows

    @Test func theRowsThatWereGivenAreCounted() throws {
        let artifact = UUID()
        let reads = add(try ok(result(rows: 42, ["artifact_id": artifact.uuidString, "artifact_version": 3])))
        let call = try #require(reads.calls.first)
        #expect(call.rows == 42 && !call.hasMore && call.outcome == .done && call.startedAt == began)
        #expect(call.artifactID == artifact && call.artifactVersion == 3)
        #expect(call.text == "SELECT id FROM orders" && !call.isTextCut)
        #expect(call.isStatement)
        #expect(reads.encoded()?.contains("secret value") == false)
    }

    @Test func aCutResultSaysThatThereIsMore() throws {
        let call = add(try ok(result(rows: 100, ["truncated": true]))).calls.first
        #expect(call?.rows == 100 && call?.hasMore == true)
    }

    /// PostgreSQL and MySQL give no columns then, and MySQL also a count of
    /// changed rows.
    @Test(arguments: [nil, 0])
    func aQueryWithoutRowsHasNone(rowsAffected: Int?) throws {
        let call = add(try ok(empty(rowsAffected: rowsAffected))).calls.first
        #expect(call?.rows == 0 && call?.rowsAffected == nil)
    }

    @Test func aChangeGivesNoRows() throws {
        let call = add(try ok(empty(rowsAffected: 3)), text: "UPDATE orders SET paid = true").calls.first
        #expect(call?.rows == nil && call?.rowsAffected == 3)
    }

    /// The lines of a plan come as rows too.
    @Test func aPlanHasNoRows() throws {
        let call = add(try ok(result(rows: 5, ["truncated": true])), of: "explain_query", text: nil).calls.first
        #expect(call?.rows == nil && call?.hasMore == false && call?.isStatement == true)
    }

    /// The numbers of the whole result are not those of the part.
    @Test func aPartOfAResultHasNoNumber() throws {
        var reads = AnswerReads()
        reads.add("run_sql", try ok(result(rows: 42)), isCut: true, text: "SELECT 1", began: began, driver: .postgres)
        reads.add("get_schema", try ok(["objects": [["name": "a"]]]), isCut: true, text: nil, began: began, driver: .postgres)
        reads.add("run_sql", .failed("a long error"), isCut: true, text: "SELECT 1", began: began, driver: .postgres)
        #expect(reads.calls.map(\.isPart) == [true, true, false])
        #expect(reads.calls.map(\.gaveRows) == [true, false, false])
        #expect(reads.calls.allSatisfy { $0.rows == nil && $0.tables == nil && !$0.hasMore })
    }

    /// The end of its result is no row.
    @Test func aChangeIsNeverAPart() throws {
        var reads = AnswerReads()
        reads.add(
            "run_sql", try ok(empty(rowsAffected: 3)), isCut: true, text: "UPDATE orders SET paid = true", began: began,
            driver: .postgres
        )
        let call = try #require(reads.calls.first)
        #expect(!call.isPart && !call.gaveRows && call.rowsAffected == 3)
    }

    @Test func aStoreWithoutSQLGivesASample() throws {
        let sample = try ok(["executed": true, "result_count": 25, "sample": Array(repeating: ["document": "x"], count: 10)])
        let call = add(sample, text: "db.orders.find()", driver: nil).calls.first
        #expect(call?.rows == 10 && call?.hasMore == true && call?.text == "db.orders.find()")
        #expect(call?.areDocuments == true)
        let query = add(try ok(result(rows: 1))), write = add(try ok(["executed": true, "type": "write"]), text: "{}", driver: nil)
        #expect(query.calls.first?.areDocuments == nil && write.calls.first?.areDocuments == nil)
    }

    /// Its tab opens without the rows.
    @Test func aSampleHasNoResultToOpen() throws {
        let sample = try ok([
            "result_count": 1, "sample": [["document": "x"]], "artifact_id": UUID().uuidString, "artifact_version": 1,
        ])
        let call = try #require(add(sample, text: "db.orders.find()", driver: nil).calls.first)
        #expect(call.rows == 1 && call.artifactID == nil && call.artifactVersion == nil)
    }

    @Test func aSearchForTotalsGivesNoRows() throws {
        let none: [String: Any] = ["executed": true, "result_count": 0, "sample": [Any]()]
        let additions: [[String: Any]] = [["aggregations": #"{"by_day":{}}"#], ["more_available": true]]
        for more in additions {
            let call = add(try ok(none.merging(more) { $1 }), text: "{}", driver: nil).calls.first
            #expect(call?.outcome == .done && call?.rows == nil && call?.hasMore == false && call?.isPart == false)
        }
        let empty = add(try ok(none), text: "{}", driver: nil)
        #expect(empty.calls.first?.rows == 0)
    }

    @Test func aSearchThatAPartOfTheServerDidNotAnswerIsAPart() throws {
        let sample = try ok(["result_count": 1, "sample": [["document": "x"]], "incomplete": "1 of 5 shards of private_host failed"])
        let reads = add(sample, text: "{}", driver: nil)
        #expect(reads.calls.first?.isPart == true && reads.calls.first?.rows == nil)
        #expect(reads.encoded()?.contains("private_host") == false)
    }

    @Test func aReadingOfTheSchemaCountsItsTables() throws {
        let collections = add(try ok(["collections": ["a", "b"]]), of: "get_schema", text: nil, driver: nil)
        #expect(collections.calls.first?.tables == 2)
        let outcome = try ok(["objects": [["name": "a"], ["name": "b"], ["name": "c"]]])
        let call = add(outcome, of: "get_schema", text: "a, b, c").calls.first
        #expect(call?.tables == 3 && call?.rows == nil && call?.isStatement == false && call?.text == "a, b, c")
    }

    // MARK: - What a call did

    @Test(arguments: [
        "UPDATE orders SET paid = true RETURNING id", "WITH gone AS (DELETE FROM orders RETURNING id) SELECT id FROM gone",
        "EXPLAIN ANALYZE DELETE FROM orders",
    ])
    func aWriteThatGivesRowsChangedData(statement: String) throws {
        let call = add(try ok(result(rows: 3)), text: statement).calls.first
        #expect(call?.rows == 3 && call?.changedData == true)
    }

    @Test func aWriteChangedDataUnlessItCountsNoRow() throws {
        let write = "UPDATE orders SET paid = true"
        for (affected, changed) in [(3, true), (nil, true), (0, nil)] as [(Int?, Bool?)] {
            let call = add(try ok(empty(rowsAffected: affected)), text: write).calls.first
            #expect(call?.outcome == .done && call?.changedData == changed)
        }
        // MySQL answers it with a count of 0.
        let truncated = add(try ok(empty(rowsAffected: 0)), text: "TRUNCATE TABLE orders", driver: .mysql)
        #expect(truncated.calls.first?.changedData == true)
    }

    @Test func aReadChangedNothing() throws {
        let query = add(try ok(result(rows: 1)))
        let script = add(try ok(["executed": true, "sample": [["document": "x"]]]), text: "db.orders.find()", driver: nil)
        #expect(query.calls.first?.changedData == false && script.calls.first?.changedData == false)
    }

    /// It is not taken for a call that changed nothing.
    @Test func whereTheTextDoesNotTellItIsNotKnown() throws {
        for statement in ["CALL close_month()", "CREATE TABLE copies (id int)"] {
            let call = add(try ok(empty(rowsAffected: nil)), text: statement).calls.first
            #expect(call?.outcome == .done && call?.changedData == nil)
        }
        for outcome in [ToolOutcome.failed("no"), .denied, nil] {
            #expect(add(outcome, text: "DELETE FROM orders").calls.first?.changedData == nil)
        }
        let search = add(
            try ok(["executed": true, "sample": [["document": "x"]]]), text: #"{"collection": "orders", "limit": 1}"#, driver: .qdrant
        )
        #expect(search.calls.first?.rows == 1 && search.calls.first?.changedData == nil)
    }

    @Test(arguments: ["write", "writeMany"])
    func aStoreWithoutSQLNamesAWrite(type: String) throws {
        let write = add(try ok(["executed": true, "type": type]), text: "db.orders.deleteOne({_id: 1})", driver: nil)
        #expect(write.calls.first?.changedData == true && write.calls.first?.rows == nil)
    }

    @Test func eachStatementOfATabTellsWhatItDid() throws {
        let statements: [[String: Any]] = [
            result(rows: 1, ["sql": "SELECT 1"]), result(rows: 1, ["sql": "DELETE FROM orders RETURNING id"]),
        ]
        let reads = add(try ok(["statements": statements, "stopped_early": false]), of: "run_tab_statements", text: nil)
        #expect(reads.calls.map(\.changedData) == [false, true])
    }

    @Test(arguments: [true, false, nil])
    func aPlanTellsWhetherItsStatementRan(ran: Bool?) throws {
        var outcome = try ok(["plan": [[String: Any]]()])
        outcome.planRanStatement = ran
        let call = try #require(add(outcome, of: "explain_query", text: nil).calls.first)
        #expect(call.planRanStatement == ran && call.isPlanAlone == (ran != true))
        #expect(call.isStatement && call.changedData == nil)
        let query = add(try ok(result(rows: 1)))
        #expect(query.calls.first?.isPlanAlone == false)
    }

    // MARK: - Several statements

    @Test func eachStatementOfATabIsACall() throws {
        let statements: [[String: Any]] = [
            result(rows: 2, ["sql": "SELECT 1"]), result(rows: 0, ["sql": "SELECT 2"]),
            ["sql": "SELECT 3", "error": "relation \"private_name\" does not exist"],
        ]
        let outcome = try ok([
            "statements": statements, "stopped_early": true, "artifact_id": UUID().uuidString, "artifact_version": 1,
        ])
        let reads = add(outcome, of: "run_tab_statements", text: nil)
        #expect(reads.calls.map(\.text) == ["SELECT 1", "SELECT 2", "SELECT 3"])
        #expect(reads.calls.map(\.outcome) == [.done, .done, .failed])
        #expect(reads.calls.map(\.rows) == [2, 0, nil])
        #expect(Set(reads.calls.map(\.artifactID)).count == 1)
        #expect(reads.encoded()?.contains("private_name") == false)
    }

    /// The answer of the tool leaves it out.
    @Test func aStatementOfATabThatWasNotApprovedIsListed() throws {
        let outcome = try ok(["statements": [result(rows: 1, ["sql": "SELECT 1"])], "stopped_early": true])
        #expect(add(outcome, of: "run_tab_statements", text: nil).calls.map(\.outcome) == [.done, .denied])
    }

    // MARK: - Without a result

    @Test func aCallWithoutAResultIsListed() {
        #expect(add(.denied).calls.map(\.outcome) == [.denied])
        #expect(add(.failed("no")).calls.map(\.outcome) == [.failed])
        #expect(add(nil).calls.map(\.outcome) == [.stopped])
        #expect(add(nil).calls.first?.rows == nil)
    }

    @Test func anErrorInAnAnswerThatIsOKIsAFailure() throws {
        let outcome = try ok(["error": "No statement found in script"])
        #expect(add(outcome, driver: nil).calls.map(\.outcome) == [.failed])
    }

    @Test func theWordsOfTheServerAreNotKept() throws {
        let error = #"duplicate key value violates unique constraint "users_key" Key (email)=(ann@example.com) password hunter2"#
        let text = try #require(add(.failed(error)).encoded())
        for part in ["ann@example.com", "users_key", "hunter2", "duplicate", "email"] { #expect(!text.contains(part)) }
    }

    // MARK: - Text

    @Test func passwordsAreMasked() {
        let reads = add(.denied, text: "CREATE USER ann PASSWORD 'hunter2'")
        #expect(reads.calls.first?.text?.hasPrefix("CREATE USER ann PASSWORD '") == true)
        #expect(reads.encoded()?.contains("hunter2") == false)
    }

    /// Cut first, the start of the password would stay.
    @Test func aPasswordWhereTheTextIsCutIsMasked() throws {
        let statement = "CREATE USER ann PASSWORD '"
        let comment = "/*" + String(repeating: "x", count: AnswerReads.longestText - statement.utf8.count - 14) + "*/"
        let start = comment + statement
        try #require(start.utf8.count == AnswerReads.longestText - 10)
        let text = start + "hunter2" + String(repeating: "z", count: 100) + "' VALID UNTIL 'infinity'"
        let call = try #require(add(.denied, text: text).calls.first)
        #expect(call.text?.hasPrefix(start) == true)
        #expect(call.text?.contains("hunter2") == false)
    }

    @Test func aLongTextIsCutBetweenCharacters() throws {
        let call = try #require(add(.denied, text: "SELECT '" + String(repeating: "đ", count: 4_000) + "'").calls.first)
        let text = try #require(call.text)
        #expect(call.isTextCut && text.utf8.count <= AnswerReads.longestText && text.utf8.count > AnswerReads.longestText - 4)
        #expect(!text.contains("\u{FFFD}"))
    }

    /// It is kept to be opened in a tab, where a script runs with the mask.
    @Test func aScriptThatCouldHoldAPasswordIsLeftOut() {
        let script = #"db.createUser({user: "ann", pwd: "hunter2"})"#
        let hidden = add(.denied, text: script, driver: nil), shown = add(.denied, text: "db.orders.find()", driver: nil)
        #expect(hidden.calls.first?.text == nil && hidden.calls.first?.isStatementLeftOut == true)
        #expect(shown.calls.first?.text == "db.orders.find()" && shown.calls.first?.isStatementLeftOut == false)
        // A proposed one is no call that ran, and is missing all the same.
        #expect(add(.denied, of: "propose_query", text: script, driver: nil).calls.first?.isStatementLeftOut == true)
        #expect(add(.denied, of: "get_schema", text: nil).calls.first?.isStatementLeftOut == false)
    }

    @Test func aTextThatIsNoStatementIsMaskedAsWords() {
        let call = add(.denied, of: "search_conversation", text: "password: hunter2").calls.first
        #expect(call?.text?.contains("hunter2") == false)
    }

    // MARK: - After a question of the assistant

    @Test func anAnswerPointsBackOnlyWhereSomethingWasRead() {
        let asked = AnswerReads(isNoAnswer: true)
        #expect(AnswerReads(after: asked, isReport: false) == AnswerReads())
        var read = asked
        read.add("run_sql", .denied, text: nil, began: began, driver: .postgres)
        let next = AnswerReads(after: read, isReport: false)
        #expect(next.continuesEarlier && !next.hasUnlistedCalls && !next.isNoAnswer && next.calls.isEmpty)
        // A second question right after the first.
        #expect(AnswerReads(after: next, isReport: false).continuesEarlier)
    }

    /// They are listed nowhere, so nothing points back to them.
    @Test func stepsThatAreNotListedStayWithTheAnswer() {
        var asked = AnswerReads(isNoAnswer: true)
        asked.hasUnlistedCalls = true
        let next = AnswerReads(after: asked, isReport: false)
        #expect(!next.continuesEarlier && next.hasUnlistedCalls)
    }

    @Test func nothingIsKnownAfterAnAnswerOfAnEarlierVersion() {
        #expect(AnswerReads(after: nil, isReport: false) == AnswerReads(isNoAnswer: true))
        #expect(AnswerReads(after: AnswerReads(), isReport: true).isNoAnswer)
    }

    // MARK: - Keeping it

    @Test func theFirstFiftyCallsAreListed() {
        var reads = AnswerReads()
        for number in 1...60 {
            let noted = reads.add("run_sql", .denied, text: "SELECT \(number)", began: began, driver: .postgres)
            #expect(noted.map(\.text) == ["SELECT \(number)"])
        }
        #expect(reads.calls.count == 50 && reads.leftOut == 10)
        #expect(reads.calls.last?.text == "SELECT 50")
    }

    @Test func itIsReadBackAsItWas() throws {
        var reads = add(try ok(result(rows: 42)))
        reads.add("run_sql", nil, text: nil, began: Date(), driver: .mysql)
        reads.hasUnlistedCalls = true
        #expect(AnswerReads(encoded: reads.encoded()) == reads)
        #expect(AnswerReads(encoded: AnswerReads(isNoAnswer: true).encoded()) == AnswerReads(isNoAnswer: true))
    }

    @Test func whatCannotBeReadIsUnknown() {
        for text in [nil, "", "{", "[]", #"{"calls": 1}"#] { #expect(AnswerReads(encoded: text) == nil) }
    }

    @Test func aFieldOfALaterVersionIsIgnored() throws {
        let reads = add(.denied)
        let encoded = try #require(reads.encoded())
        var object = try #require(try JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        object["later"] = ["a": 1]
        var calls = try #require(object["calls"] as? [[String: Any]])
        calls[0]["later"] = true
        object["calls"] = calls
        let text = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        #expect(AnswerReads(encoded: text) == reads)
    }
}
