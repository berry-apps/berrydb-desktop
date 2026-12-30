import BerryDriverKit
import Foundation
import Testing

@testable import BerryAI
@testable import BerryUI

/// Answers with what ran for them.
enum AnswerReadsSamples {
    static let day = Date(timeIntervalSince1970: 1_770_000_000)

    static func call(
        _ tool: String = "run_sql", _ outcome: AnswerReads.Call.Outcome = .done, at time: Date = day,
        rows: Int? = nil, hasMore: Bool = false, areDocuments: Bool? = nil, isPart: Bool = false, rowsAffected: Int64? = nil, changedData: Bool? = nil,
        planRan: Bool? = nil, tables: Int? = nil, text: String? = "SELECT id FROM orders", isTextCut: Bool = false, artifact: UUID? = nil
    ) -> AnswerReads.Call {
        AnswerReads.Call(
            tool: tool, startedAt: time, outcome: outcome, rows: rows, hasMore: hasMore,
            areDocuments: areDocuments, isPart: isPart,
            rowsAffected: rowsAffected, changedData: changedData, planRanStatement: planRan,
            tables: tables, text: text, isTextCut: isTextCut, artifactID: artifact, artifactVersion: artifact == nil ? nil : 2
        )
    }

    /// `calls` are noted from results of tools, as in a turn.
    static func reads(_ results: [(tool: String, outcome: ToolOutcome?)]) -> AnswerReads {
        var reads = AnswerReads()
        for (tool, outcome) in results {
            reads.add(tool, outcome, text: tool == "get_schema" ? nil : "SELECT id FROM orders", began: day, driver: .postgres)
        }
        return reads
    }

    /// Of a store without SQL.
    static func ofDocuments(_ outcomes: [ToolOutcome?]) -> AnswerReads {
        var reads = AnswerReads()
        for outcome in outcomes { reads.add("run_sql", outcome, text: "db.orders.find()", began: day, driver: nil) }
        return reads
    }

    static func documents(_ count: Int, of found: Int? = nil) -> ToolOutcome {
        let sample = Array(repeating: #"{"document":"x"}"#, count: count).joined(separator: ",")
        return .ok(#"{"executed":true,"result_count":\#(found ?? count),"sample":[\#(sample)]}"#)
    }

    static func rows(_ count: Int, hasMore: Bool = false, artifact: UUID? = nil) -> ToolOutcome {
        let rows = Array(repeating: #"["1"]"#, count: count).joined(separator: ",")
        let kept = artifact.map { #","artifact_id":"\#($0.uuidString)","artifact_version":2"# } ?? ""
        return .ok(#"{"columns":["id"],"rows":[\#(rows)],"truncated":\#(hasMore)\#(kept)}"#)
    }

    /// Nothing was run after the question, but something before it.
    static var afterAQuestion: AnswerReads { AnswerReads(after: reads([("run_sql", rows(1))]), isReport: false) }

    /// Of a tab, whose result has the statement: `reads` gives the others a
    /// SELECT, which gives rows.
    static let changeInATab = ToolOutcome.ok(#"{"statements":[{"sql":"DELETE FROM orders","columns":[],"rows":[]}]}"#)
}

@Suite("Words for what was read for an answer")
struct AnswerReadsTextTests {
    private typealias Samples = AnswerReadsSamples

    private func summary(_ results: [(tool: String, outcome: ToolOutcome?)]) -> String? {
        AnswerReadsText.summary(Samples.reads(results))
    }

    // MARK: - All calls

    private let schema: (tool: String, outcome: ToolOutcome?) = ("get_schema", .ok(#"{"objects":[{},{}]}"#))
    private let failed: (tool: String, outcome: ToolOutcome?) = ("run_sql", .failed("no"))
    private let change: (tool: String, outcome: ToolOutcome?) = ("run_tab_statements", AnswerReadsSamples.changeInATab)

    private func plan(ran: Bool? = false) -> (tool: String, outcome: ToolOutcome?) {
        var outcome = ToolOutcome.ok(#"{"plan":[]}"#)
        outcome.planRanStatement = ran
        return ("explain_query", outcome)
    }

    @Test func theRowsOfTheStatementsAreAdded() {
        #expect(summary([("run_sql", Samples.rows(0))]) == "Read: 0 rows from 1 statement")
        #expect(summary([schema, ("run_sql", Samples.rows(1))]) == "Read: 1 row from 1 statement")
        #expect(
            summary([("run_sql", Samples.rows(100, hasMore: true)), ("run_sql", Samples.rows(42))])
                == "Read: at least 142 rows from 2 statements"
        )
    }

    @Test func aStoreWithoutSQLGivesDocuments() {
        func summary(_ outcomes: ToolOutcome?...) -> String? { AnswerReadsText.summary(Samples.ofDocuments(outcomes)) }
        #expect(summary(Samples.documents(0)) == "Read: 0 documents from 1 statement")
        #expect(summary(Samples.documents(1)) == "Read: 1 document from 1 statement")
        #expect(summary(Samples.documents(2), Samples.documents(3)) == "Read: 5 documents from 2 statements")
        #expect(summary(Samples.documents(1, of: 2)) == "Read: at least 1 document from 1 statement")
        #expect(
            summary(Samples.documents(10, of: 25), Samples.documents(2), nil)
                == "Read: at least 12 documents from 2 statements · 1 statement did not complete"
        )
        #expect(summary(.failed("no")) == "No statement gave a result.")
    }

    /// The answer can rest on what is missing.
    @Test func statementsWithoutAResultAreSaidBesideTheRows() {
        let read: (tool: String, outcome: ToolOutcome?) = ("run_sql", Samples.rows(42))
        for ending in [ToolOutcome.failed("no"), .denied, nil] {
            #expect(summary([read, ("run_sql", ending)]) == "Read: 42 rows from 1 statement · 1 statement did not complete")
        }
        #expect(
            summary([read, failed, ("run_sql", .denied), ("run_sql", nil)])
                == "Read: 42 rows from 1 statement · 3 statements did not complete"
        )
        // Another tool that failed is no statement.
        #expect(summary([read, ("get_schema", .failed("no"))]) == "Read: 42 rows from 1 statement")
    }

    @Test func statementsWithoutRowsAreSaidBesideTheRows() {
        let read: (tool: String, outcome: ToolOutcome?) = ("run_sql", Samples.rows(42))
        #expect(summary([read, change]) == "Read: 42 rows from 1 statement · 1 other statement ran")
        #expect(
            summary([change, read, change, failed])
                == "Read: 42 rows from 1 statement · 2 other statements ran · 1 statement did not complete"
        )
    }

    @Test func withoutRowsTheLineSaysWhatRan() {
        #expect(summary([]) == nil)
        #expect(summary([change]) == "Ran: 1 statement")
        #expect(summary([schema, change, change]) == "Ran: 2 statements")
        #expect(summary([change, change, failed]) == "Ran: 2 statements · 1 statement did not complete")
        #expect(summary([failed, ("run_sql", .denied)]) == "No statement gave a result.")
        #expect(summary([schema]) == "Read: the schema")
        #expect(summary([("search_schema", .ok("{}")), ("get_stats", .ok("{}"))]) == "Steps: 2")
    }

    /// The plan of a DELETE did not delete.
    @Test(arguments: [false, nil])
    func aPlanIsNoStatementThatRan(ran: Bool?) {
        let plan = plan(ran: ran)
        #expect(summary([plan]) == "Read: a query plan")
        #expect(summary([schema, plan]) == "Read: a query plan")
        #expect(summary([plan, failed]) == "Read: a query plan · 1 statement did not complete")
        #expect(summary([plan, ("run_sql", Samples.rows(3))]) == "Read: 3 rows from 1 statement")
        #expect(summary([plan, change]) == "Ran: 1 statement")
        #expect(summary([plan, ("get_stats", .ok("{}"))]) == "Steps: 2")
    }

    @Test func aPlanThatWasMeasuredRanItsStatement() {
        #expect(summary([plan(ran: true)]) == "Ran: 1 statement")
        #expect(summary([plan(ran: true), ("run_sql", Samples.rows(3))]) == "Read: 3 rows from 1 statement · 1 other statement ran")
    }

    /// Those that are not listed can have read more.
    @Test func pastTheListTheNumberIsTheLeast() {
        #expect(
            summary(Array(repeating: ("run_sql", Samples.rows(1)), count: 52)) == "Read: at least 50 rows from at least 50 statements"
        )
    }

    @Test func withStepsThatAreNotListedTheNumbersAreTheLeast() {
        func summary(_ results: [(tool: String, outcome: ToolOutcome?)]) -> String? {
            var reads = Samples.reads(results)
            reads.hasUnlistedCalls = true
            return AnswerReadsText.summary(reads)
        }
        #expect(summary([("run_sql", Samples.rows(5))]) == "Read: at least 5 rows from at least 1 statement")
        // "At least 0 rows" would say nothing.
        #expect(summary([("run_sql", Samples.rows(0))]) == "Ran: at least 1 statement")
        for call in [schema, failed, plan()] { #expect(summary([call]) == "Steps: at least 1") }
    }

    /// The number of rows in a part, a kept result or a tab is not known.
    @Test(arguments: ["get_artifact", "read_artifact_chunk", "read_current_tab", "mcp:server:query"])
    func rowsThatAreNotCountedMakeTheNumberTheLeast(tool: String) {
        #expect(summary([("run_sql", Samples.rows(5)), (tool, .ok("{}"))]) == "Read: at least 5 rows from 1 statement")
        #expect(summary([("run_sql", Samples.rows(5)), (tool, .failed("no"))]) == "Read: 5 rows from 1 statement")
        #expect(summary([schema, (tool, .ok("{}"))]) == "Steps: 2")
    }

    @Test func aPartOfAResultIsSaidWhereNoNumberIsKnown() {
        var reads = AnswerReads()
        reads.add("run_sql", Samples.rows(100), isCut: true, text: "SELECT 1", began: Samples.day, driver: .postgres)
        #expect(AnswerReadsText.summary(reads) == "Read: a part of the result of 1 statement")
        reads.add("run_sql", Samples.rows(100), isCut: true, text: "SELECT 2", began: Samples.day, driver: .postgres)
        reads.add("run_sql", .denied, text: "SELECT 3", began: Samples.day, driver: .postgres)
        #expect(AnswerReadsText.summary(reads) == "Read: a part of the result of 2 statements · 1 statement did not complete")
        reads.add("run_sql", Samples.rows(3), text: "SELECT 4", began: Samples.day, driver: .postgres)
        #expect(AnswerReadsText.summary(reads) == "Read: at least 3 rows from 3 statements · 1 statement did not complete")
    }

    /// It has no rows, and is not named as the whole.
    @Test func aPartOfTheSchemaIsAStep() {
        var reads = AnswerReads()
        reads.add("get_schema", .ok(#"{"objects":[{}]}"#), isCut: true, text: nil, began: Samples.day, driver: .postgres)
        #expect(AnswerReadsText.summary(reads) == "Steps: 1")
        reads.add("run_sql", Samples.rows(3), text: "SELECT 2", began: Samples.day, driver: .postgres)
        #expect(AnswerReadsText.summary(reads) == "Read: 3 rows from 1 statement")
    }

    // MARK: - Below the answer

    private static let none = "No statement ran for this answer."

    /// A number in it can be invented, whatever else was read.
    @Test(arguments: ["get_schema", "search_schema", "propose_sql", "get_stats", "get_artifact_overview"])
    func anAnswerWithoutAStatementSaysSo(tool: String) {
        #expect(AnswerReadsText.notes(AnswerReads(), hasList: false) == [Self.none])
        #expect(AnswerReadsText.notes(Samples.reads([(tool, .ok("{}"))]), hasList: true) == [Self.none])
        #expect(AnswerReadsText.notes(Samples.reads([(tool, .failed("no"))]), hasList: true) == [Self.none])
    }

    /// Each can have run a statement, also when it did not end well.
    @Test(arguments: [
        "run_sql", "run_tab_statements", "get_sample_rows", "explain_query", "mcp:server:query", "perform_ui_action",
    ])
    func whereAStatementCanHaveRunNothingIsSaid(tool: String) {
        for outcome in [ToolOutcome.ok("{}"), .failed("no"), .denied, nil] {
            #expect(AnswerReadsText.notes(Samples.reads([(tool, outcome)]), hasList: true).isEmpty)
        }
        #expect(AnswerReadsText.notes(Samples.reads([("get_schema", .ok("{}")), (tool, .denied)]), hasList: true).isEmpty)
    }

    /// Rows were read then, though no statement ran.
    @Test(arguments: ["get_artifact", "read_artifact_chunk", "read_current_tab"])
    func besideRowsOfATabNothingIsSaid(tool: String) {
        #expect(AnswerReadsText.notes(Samples.reads([(tool, .ok("{}"))]), hasList: true).isEmpty)
        #expect(AnswerReadsText.notes(Samples.reads([(tool, .failed("no"))]), hasList: true) == [Self.none])
    }

    /// In these cases it is not known that none ran.
    @Test func whatIsNotListedIsSaid() {
        var others = AnswerReads()
        others.hasUnlistedCalls = true
        #expect(AnswerReadsText.notes(others, hasList: false) == ["Other steps ran and are not listed."])
        #expect(
            AnswerReadsText.notes(Samples.afterAQuestion, hasList: false) == ["The steps before the question are listed further up."]
        )
        let many = Samples.reads(Array(repeating: schema, count: 52))
        #expect(AnswerReadsText.notes(many, hasList: true).isEmpty)
    }

    @Test func whatAListLeavesOutIsSaidAtItsEnd() {
        var reads = Samples.reads(Array(repeating: ("run_sql", Samples.rows(1)), count: 52))
        #expect(AnswerReadsText.listNotes(reads, hasEveryCall: false) == ["2 more steps are not listed."])
        reads.hasUnlistedCalls = true
        let others = "Other steps ran and are not listed."
        #expect(AnswerReadsText.listNotes(reads, hasEveryCall: false) == ["2 more steps are not listed.", others])
        #expect(AnswerReadsText.listNotes(reads, hasEveryCall: true) == [others])
        #expect(AnswerReadsText.notes(reads, hasList: true).isEmpty)
        #expect(AnswerReadsText.listNotes(Samples.reads([schema]), hasEveryCall: false).isEmpty)
    }

    @Test func nothingIsSaidBelowAQuestionOfTheAssistant() {
        var asked = AnswerReads(isNoAnswer: true)
        #expect(AnswerReadsText.notes(asked, hasList: false).isEmpty)
        asked.hasUnlistedCalls = true
        #expect(AnswerReadsText.notes(asked, hasList: false).isEmpty)
    }

    // MARK: - One call

    @Test func aCallSaysHowItEnded() {
        #expect(AnswerReadsText.result(Samples.call(rows: 0)) == "0 rows")
        #expect(AnswerReadsText.result(Samples.call(rows: 1)) == "1 row")
        #expect(AnswerReadsText.result(Samples.call(rows: 42)) == "42 rows")
        #expect(AnswerReadsText.result(Samples.call(rows: 100, hasMore: true)) == "first 100 rows, there are more")
        #expect(AnswerReadsText.result(Samples.call(rows: 1, hasMore: true)) == "first row, there are more")
        #expect(AnswerReadsText.result(Samples.call(isPart: true)) == "only a part was read")
        #expect(AnswerReadsText.result(Samples.call("run_sql", .denied)) == "Denied")
        #expect(AnswerReadsText.result(Samples.call("run_sql", .failed)) == "Failed")
        #expect(AnswerReadsText.result(Samples.call("run_sql", .stopped)) == "Stopped")
        #expect(AnswerReadsText.result(Samples.call(rowsAffected: 3)) == "3 row(s) affected")
        #expect(AnswerReadsText.result(Samples.call("explain_query")) == "Completed")
    }

    @Test func aCallOfAStoreWithoutSQLSaysDocuments() {
        let words = [0, 1, 7].map { AnswerReadsText.result(Samples.call(rows: $0, areDocuments: true)) }
        #expect(words == ["0 documents", "1 document", "7 documents"])
        let more = [1, 10].map { AnswerReadsText.result(Samples.call(rows: $0, hasMore: true, areDocuments: true)) }
        #expect(more == ["first document, there are more", "first 10 documents, there are more"])
        #expect(AnswerReadsText.result(Samples.call(areDocuments: true, isPart: true)) == "only a part was read")
        #expect(AnswerReadsText.spoken(Samples.call(rows: 7, areDocuments: true), time: "14:32") == "Running SQL, 14:32, 7 documents")
    }

    /// Otherwise the rows of an UPDATE with RETURNING look like those of a
    /// query. The count of an UPDATE says it already.
    @Test func aCallThatChangedDataSaysSo() {
        #expect(AnswerReadsText.result(Samples.call(rows: 3, changedData: true)) == "3 rows · changed data")
        #expect(AnswerReadsText.result(Samples.call(isPart: true, changedData: true)) == "only a part was read · changed data")
        #expect(AnswerReadsText.result(Samples.call(changedData: true)) == "Completed · changed data")
        #expect(AnswerReadsText.result(Samples.call(rowsAffected: 0, changedData: true)) == "0 row(s) affected · changed data")
        #expect(AnswerReadsText.result(Samples.call(rowsAffected: 3, changedData: true)) == "3 row(s) affected")
    }

    /// What is not known is not called unchanged.
    @Test(arguments: [false, nil])
    func aCallThatIsNotKnownToHaveChangedDataSaysNothing(changedData: Bool?) {
        #expect(AnswerReadsText.result(Samples.call(rows: 3, changedData: changedData)) == "3 rows")
        #expect(AnswerReadsText.result(Samples.call(changedData: changedData)) == "Completed")
    }

    @Test func samplesAndTablesHaveTheirOwnWords() {
        #expect(AnswerReadsText.result(Samples.call("get_sample_rows", rows: 5, text: "orders")) == "5 sample rows of orders")
        #expect(AnswerReadsText.result(Samples.call("get_sample_rows", rows: 1, text: "orders")) == "1 sample row of orders")
        #expect(AnswerReadsText.result(Samples.call("get_schema", tables: 1)) == "1 table")
        #expect(AnswerReadsText.result(Samples.call("get_schema", tables: 12)) == "12 tables")
    }

    @Test func voiceOverReadsACallAsOneSentence() {
        #expect(AnswerReadsText.spoken(Samples.call(rows: 42), time: "14:32") == "Running SQL, 14:32, 42 rows")
    }

    @Test func aResultThatDoesNotOpenSaysWhy() {
        #expect(AnswerReadsText.problem(.opened) == nil)
        #expect(AnswerReadsText.problem(.noLongerKept) == "This version is no longer kept on this Mac.")
        #expect(AnswerReadsText.problem(.notFound) == "This result could not be opened.")
    }

    // MARK: - What is never said

    /// Nothing compares the answer with what was read.
    @Test func noTextSaysThatTheAnswerIsRight() {
        var others = Samples.afterAQuestion
        others.hasUnlistedCalls = true
        let results: [[(tool: String, outcome: ToolOutcome?)]] = [
            [("run_sql", Samples.rows(2))], [("run_sql", Samples.rows(2, hasMore: true))], [("run_sql", .denied)],
            [("get_stats", .ok("{}"))], [("get_schema", .ok(#"{"objects":[]}"#))],
        ]
        let summaries = results.map { summary($0) ?? "" }
        let calls = [
            Samples.call(rows: 2), Samples.call(rows: 2, hasMore: true), Samples.call(rows: 2, changedData: true),
            Samples.call("run_sql", .failed), Samples.call("run_sql", .denied),
            Samples.call("run_sql", .stopped), Samples.call("explain_query"), Samples.call("get_schema", tables: 2),
            Samples.call("get_sample_rows", rows: 2, text: "orders"),
        ].map { AnswerReadsText.result($0) }
        let notes = AnswerReadsText.notes(AnswerReads(), hasList: false) + AnswerReadsText.notes(others, hasList: false)
        let problems = [OpenedResult.noLongerKept, .notFound].compactMap(AnswerReadsText.problem)
        for text in summaries + calls + notes + problems {
            #expect(!text.isEmpty)
            for word in ["check", "verif", "correct", "match", "identical", "proof", "evidence"] {
                #expect(!text.lowercased().contains(word), "\(text)")
            }
        }
    }
}
