import BerryCore
import BerryDriverKit
import Foundation
import Testing

@testable import BerryAI
@testable import BerryUI

/// The text that a person pastes into a ticket.
@Suite("An answer copied with its statements")
struct AnswerReadsMarkdownTests {
    private typealias Samples = AnswerReadsSamples

    private func copied(_ reads: AnswerReads, answer: String = "42 orders.", isComplete: Bool = true) -> String {
        AnswerReadsText.markdown(answer, isComplete: isComplete, reads: reads) { _ in "09:40" }
    }

    /// With one call.
    private func copied(
        _ statement: String?, _ outcome: ToolOutcome?, of tool: String = "run_sql", driver: DriverID? = .postgres
    ) -> String {
        var reads = AnswerReads()
        reads.add(tool, outcome, text: statement, began: Samples.day, driver: driver)
        return copied(reads)
    }

    private static let time = "The time is when the assistant asked. A statement that needs approval runs later."
    private static let notCopied = "The results themselves are not in this text."

    @Test func eachStatementHasItsTextAndItsEnd() {
        var reads = AnswerReads()
        reads.add("run_sql", Samples.rows(100, hasMore: true), text: "SELECT id\nFROM orders\n", began: Samples.day, driver: .postgres)
        reads.add("run_sql", .denied, text: "DELETE FROM orders", began: Samples.day, driver: .postgres)
        #expect(copied(reads) == """
        42 orders.

        **Read: at least 100 rows from 1 statement · 1 statement did not complete**

        **1. Running SQL** · 09:40 · first 100 rows, there are more

        ```
        SELECT id
        FROM orders
        ```

        **2. Running SQL** · 09:40 · Denied

        ```
        DELETE FROM orders
        ```

        \(Self.notCopied)

        \(Self.time)

        """)
    }

    @Test func whereNothingRanTheTextSaysSo() {
        #expect(copied(AnswerReads()) == "42 orders.\n\nNo statement ran for this answer.\n")
    }

    @Test func documentsAreNotCalledRows() {
        let text = copied(Samples.ofDocuments([Samples.documents(10, of: 25)]))
        #expect(text.contains("first 10 documents, there are more") && text.contains("db.orders.find()"))
        #expect(!text.contains("row"))
    }

    // MARK: - What is missing

    @Test func aFailureSaysThatItsMessageIsNotKept() {
        let failed = copied("SELECT 1", .failed("relation private_name does not exist"))
        #expect(failed.contains(" · Failed\n") && failed.contains("The error message is not kept."))
        #expect(!failed.contains("private_name"))
        // It gave none.
        #expect(!failed.contains(Self.notCopied))
        for outcome in [ToolOutcome.denied, nil] { #expect(!copied("SELECT 1", outcome).contains("The error message")) }
        #expect(copied("SELECT 1", nil).contains(" · Stopped\n"))
    }

    @Test func aCutStatementSaysSo() {
        let long = "SELECT '" + String(repeating: "x", count: AnswerReads.longestText) + "'"
        #expect(copied(long, Samples.rows(1)).contains("x\n```\n\nOnly the start of this text is kept.\n"))
        #expect(!copied("SELECT 1", Samples.rows(1)).contains("Only the start"))
    }

    @Test func aMaskedPasswordStaysMaskedAndIsNamed() {
        let masked = copied("CREATE USER ann PASSWORD 'hunter2'", .denied)
        #expect(masked.contains(SQLSecretRedactor.mask) && masked.contains("A password in this text is masked."))
        #expect(!masked.contains("hunter2"))
        #expect(!copied("CREATE USER ann", .denied).contains("masked"))
    }

    @Test(arguments: ["run_sql", "propose_query"])
    func aScriptThatIsLeftOutIsNamed(tool: String) {
        let script = copied(#"db.createUser({user: "ann", pwd: "hunter2"})"#, .denied, of: tool, driver: nil)
        #expect(script.contains("The text of this statement is not kept.") && !script.contains("hunter2"))
    }

    @Test func aStepWithoutAStatementMissesNone() {
        let schema = copied(nil, .ok(#"{"objects":[{}]}"#), of: "get_schema")
        #expect(!schema.contains("is not kept"))
        // Nor one that could have waited for an approval.
        #expect(schema.contains(" · 09:40 · 1 table\n") && !schema.contains(Self.time))
    }

    @Test func stepsThatAreNotListedAreNamed() {
        var reads = Samples.reads(Array(repeating: ("run_sql", Samples.rows(1)), count: 52))
        reads.hasUnlistedCalls = true
        let text = copied(reads)
        #expect(text.contains("**50. ") && !text.contains("**51. "))
        #expect(text.contains("\n\n2 more steps are not listed.\n\nOther steps ran and are not listed.\n\n"))
        var others = AnswerReads()
        others.hasUnlistedCalls = true
        #expect(copied(others) == "42 orders.\n\nOther steps ran and are not listed.\n")
    }

    /// In a ticket nothing is further up.
    @Test func stepsBeforeAQuestionAreNamed() {
        #expect(copied(Samples.afterAQuestion) == "42 orders.\n\nThe steps before the question are not in this text.\n")
    }

    /// The assistant asks again, after more steps.
    @Test func stepsBeforeASecondQuestionAreNamed() {
        var asked = Samples.afterAQuestion
        asked.isNoAnswer = true
        asked.add("run_sql", Samples.rows(1), text: "SELECT 1", began: Samples.day, driver: .postgres)
        #expect(AnswerReadsText.notes(asked, hasList: true).isEmpty)
        #expect(copied(asked, answer: "Which one?").hasPrefix(
            "Which one?\n\nThe steps before the question are not in this text.\n\n**Read: 1 row from "
        ))
    }

    @Test func aPartOfAResultHasNoNumber() {
        var reads = AnswerReads()
        reads.add("run_sql", Samples.rows(100), isCut: true, text: "SELECT 1", began: Samples.day, driver: .postgres)
        let text = copied(reads)
        #expect(text.contains("**Read: a part of the result of 1 statement**") && text.contains(" · only a part was read\n"))
        #expect(!text.contains("100"))
    }

    @Test func anAnswerThatIsNotCompleteSaysSo() {
        let text = "42 orders.\n\nThe answer was stopped before it was complete.\n"
        #expect(copied(AnswerReads(), isComplete: false).hasPrefix(text + "\n"))
        #expect(AnswerReadsText.message("42 orders.", isComplete: false) == text)
        let open = AnswerReadsText.message("Run:\n```sql\nSELECT 1", isComplete: false)
        #expect(open == "Run:\n```sql\nSELECT 1\n```\n\nThe answer was stopped before it was complete.\n")
        // A whole one is copied as it is.
        #expect(AnswerReadsText.message("42 orders.\n", isComplete: true) == "42 orders.\n")
    }

    @Test func wordsForWhatWasNotSentAreExplained() {
        let note = "Words such as VALUE_1 and NAME_1 stand for what was not sent."
        #expect(copied(AnswerReads(), answer: "VALUE_1 is no date.").contains(note))
        #expect(!copied(AnswerReads()).contains(note))
    }

    // MARK: - Markdown

    /// It would end the block, and the rest of the statement would be read as
    /// Markdown.
    @Test func backticksInAStatementDoNotEndItsBlock() {
        let text = copied("SELECT '\n```\n# no title\n````'", Samples.rows(1))
        #expect(text.contains("\n`````\nSELECT '\n```\n# no title\n````'\n`````\n"))
    }

    /// The name is the argument of the tool, which can be any text.
    @Test func theTableOfASampleStandsOnlyInItsBlock() {
        let text = copied("![x](https://example.com)", Samples.rows(5), of: "get_sample_rows")
        #expect(text.contains("**1. Sampling rows** · 09:40 · 5 rows\n\n```\n![x](https://example.com)\n```\n"))
        #expect(text.components(separatedBy: "example.com").count == 2)
    }

    @Test(arguments: [
        ("Run:\n```sql\nSELECT 1", "\n```"), ("~~~~\n```\nSELECT 1\n~~~", "\n~~~~"), ("1. Run:\n   ```sql\n   SELECT 1", "\n   ```"),
        ("- ```sql\n  SELECT 1", "\n  ```"), ("> ```\n> SELECT 1", "\n> ```"),
        // The item or the quote ends, and its block with it. The last fence
        // begins another one.
        ("1. Run:\n   ```sql\n   SELECT 1\n```", "\n```"), ("> ```\n> SELECT 1\n\n```\nSELECT 2", "\n```"),
        // A tab goes on to the next fourth column.
        ("-\t```sql\n\tSELECT 1", "\n    ```"),
        // In the outer item again, and in the inner one.
        ("- One\n  - Two\n\n  ```sql\n  SELECT 1", "\n  ```"), ("- One\n  - ```sql\n    SELECT 1", "\n    ```"),
    ])
    func aBlockThatTheAnswerLeavesOpenIsEnded(answer: String, end: String) {
        #expect(copied(AnswerReads(), answer: answer, isComplete: false).hasPrefix(answer + end + "\n\nThe answer was stopped"))
    }

    @Test(arguments: [
        "Run:\n```sql\nSELECT 1\n```", "- ```sql\n  SELECT 1\n  ```\n\nDone.", "~~~\n```\n~~~~", "```\r\nSELECT 1\r\n```\r\nDone.",
        // Without a list the block goes on in a line that is less indented.
        "Run:\n  ```sql\nSELECT 1\n  ```", "1. One\n\nRun:\n   ```sql\nSELECT 1\n   ```", "1. ```\n   SELECT 1\n\nDone.",
        "Use ```SELECT 1``` here.", "```SELECT 1``` counts them.",
        "-\t```sql\n\tSELECT 1\n\t```\n\nDone.", "1.\tRun:\n\n\t```sql\n\tSELECT 1\n\t```",
        // The block ends with the outer item, or with the inner one.
        "- One\n  - Two\n\n  ```sql\n  SELECT 1\n\nDone.", "- One\n  - ```sql\n    SELECT 1\n\n  Done.",
    ])
    func anAnswerWithWholeBlocksIsCopiedAsItIs(answer: String) {
        #expect(copied(AnswerReads(), answer: answer) == answer + "\n\nNo statement ran for this answer.\n")
    }
}
