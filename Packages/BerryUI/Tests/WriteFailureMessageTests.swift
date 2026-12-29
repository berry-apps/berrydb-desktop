@testable import BerryCore
import BerryDriverKit
import Foundation
import Testing
@testable import BerryUI

/// What the grid, the designers and the imports say about a write that
/// failed after part of it was applied. The messages are resolved against
/// vi.lproj, since in English a missing entry reads the same as a present one.
@Suite("Write failure message")
struct WriteFailureMessageTests {
    private let refused = DriverError.queryFailed(message: "Duplicate column", code: nil)

    private func vietnamese() throws -> Bundle {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    private func partial(
        applied: [String], total: Int, notRun: [String] = [], error: DriverError? = nil, mayBeApplied: Bool = false
    ) -> PartialApplyError {
        PartialApplyError(
            applied: applied, failedStatement: "FAILED STATEMENT", notRun: notRun, total: total,
            failedAt: StatementFailure(index: applied.count, line: nil, error: error ?? refused),
            failedMayBeApplied: mayBeApplied
        )
    }

    @Test func saysThatTheServerDidNotConfirm() throws {
        let error = UnconfirmedApplyError(cause: refused, total: 2)
        let lines = writeFailureMessage(error, bundle: try vietnamese()).components(separatedBy: "\n")
        #expect(lines.count == 2 && lines[0].contains("Duplicate column") && lines[0].contains("không xác nhận"))
        #expect(lines[1].contains("Không rõ"))
    }

    @Test func namesTheStatementsThatStayApplied() throws {
        let error = partial(applied: ["ALTER TABLE t\n  ADD a INT"], total: 3)

        let message = writeFailureMessage(error, bundle: try vietnamese())

        #expect(message.contains("ALTER TABLE t ADD a INT"))
        #expect(message.contains("1 trên 3"))
        #expect(message.contains("Duplicate column"))
    }

    /// The grid's status bar shows one line of the message, so the first
    /// line has to say that statements stay applied.
    @Test(arguments: ["en", "vi"])
    func saysOnTheFirstLineThatStatementsStay(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let message = writeFailureMessage(partial(applied: ["INSERT 1"], total: 3), bundle: try #require(Bundle(path: path)))

        let firstLine = try #require(message.components(separatedBy: "\n").first)
        #expect(firstLine.contains(language == "vi" ? "1 trên 3" : "1 of 3"))
        #expect(firstLine.contains("Duplicate column"))
    }

    @Test func saysWhereTheStatementIsThatBringsAKeyBack() throws {
        var error = partial(applied: ["ALTER TABLE t DROP FOREIGN KEY k"], total: 2)
        error.restoring = ["ALTER TABLE t ADD CONSTRAINT k FOREIGN KEY (a) REFERENCES p (id)"]
        let lines = writeFailureMessage(error, namingTheRest: true, bundle: try vietnamese()).components(separatedBy: "\n")
        #expect(lines.first?.contains(restoringTabTitle(for: error.restoring, bundle: try vietnamese())) == true)
        #expect(lines.dropFirst().first?.contains("Duplicate column") == true)
        #expect(lines.contains("ALTER TABLE t DROP FOREIGN KEY k") && lines.last == "FAILED STATEMENT")
    }

    /// Which statement it was, the server's words, and what became of those
    /// before it.
    @Test(arguments: ["en", "vi"])
    func saysThatNothingOfAPlanStaysApplied(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        func text(_ index: Int, mayBeApplied: Bool = false) -> [String] {
            let error = UndoneApplyError(
                failedStatement: "FAILED STATEMENT", failedAt: StatementFailure(index: index, line: nil, error: refused), total: 3,
                failedMayBeApplied: mayBeApplied
            )
            return writeFailureMessage(error, bundle: bundle).components(separatedBy: "\n")
        }
        let (first, second, unknown) = (text(0), text(1), text(0, mayBeApplied: true))
        #expect(first.first?.contains(language == "vi" ? "1 trên 3" : "1 of 3") == true)
        #expect(second.first?.contains(language == "vi" ? "2 trên 3" : "2 of 3") == true)
        for lines in [first, second, unknown] {
            #expect(lines.count == 3 && lines[1] == "FAILED STATEMENT")
            #expect(lines.first?.contains("Duplicate column") == true)
        }
        #expect(Set([first, second, unknown].compactMap(\.last)).count == 3)
        #expect(second.last?.contains(language == "vi" ? "đã được hoàn lại" : "were rolled back") == true)
    }

    /// The statements before it stay, so nothing may say otherwise.
    @Test(arguments: ["en", "vi"])
    func aTableThatChangedDuringARunIsNoReasonToSayThatNothingWasApplied(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let changed = TableChangedError(table: TableRef(name: "orders"))
        let error = PartialApplyError(
            applied: ["ALTER TABLE a"], failedStatement: "ALTER TABLE orders", notRun: [], total: 2,
            failedAt: StatementFailure(index: 1, line: nil, error: changed), failedMayBeApplied: false
        )
        for message in [writeFailureMessage(error, bundle: bundle), reviewFailureMessage(error, bundle: bundle)] {
            #expect(message.contains("“orders”") && message.contains(language == "vi" ? "1 trên 2" : "1 of 2"))
            #expect(message.contains(language == "vi" ? "câu lệnh này chưa chạy" : "this statement was not run"))
            #expect(!message.contains(language == "vi" ? "chưa có gì được áp dụng" : "nothing was applied"))
        }
        // Before the first statement it is true.
        #expect(reviewFailureMessage(changed, bundle: bundle).contains(language == "vi" ? "chưa có gì được áp dụng" : "nothing was applied"))
        #expect(reviewFailureMessage(changed, isDesigner: true, bundle: bundle) == writeFailureMessage(changed, bundle: bundle))
    }

    @Test func aReviewNamesTheStatementWhereItShowedSeveral() {
        func undone(_ total: Int, mayBeApplied: Bool = false) -> UndoneApplyError {
            UndoneApplyError(
                failedStatement: "FAILED STATEMENT", failedAt: StatementFailure(index: total - 1, line: nil, error: refused), total: total,
                failedMayBeApplied: mayBeApplied
            )
        }
        #expect(reviewFailureMessage(undone(1)) == writeFailureMessage(refused))
        #expect(reviewFailureMessage(undone(2)) == writeFailureMessage(undone(2)))
        #expect(reviewFailureMessage(undone(2), isDesigner: true) == writeFailureMessage(refused))
        #expect(reviewFailureMessage(undone(1, mayBeApplied: true)).contains("FAILED STATEMENT"))
    }

    /// What was dropped to be made again is not always a key.
    @Test func saysWhereALostIndexComesBackFrom() throws {
        var error = partial(applied: ["DROP INDEX CONCURRENTLY i"], total: 2)
        error.restoring = ["CREATE INDEX i ON t (a)"]
        let message = writeFailureMessage(error, namingTheRest: true)
        #expect(message.hasPrefix("Something that was to be replaced is gone") && message.contains("Restore what was removed"))
    }

    @Test(arguments: [UnfinishedChangeError.Remains.invalidIndex("i"), .possibleIndex("i"), .uncheckedConstraint("c"), .possibleConstraint("c")])
    func namesWhatAFailedStepLeft(remains: UnfinishedChangeError.Remains) throws {
        let removal = "DROP INDEX CONCURRENTLY i"
        let error = UnfinishedChangeError(remains: remains, removal: removal, cause: refused)
        let lines = writeFailureMessage(error, bundle: try vietnamese()).components(separatedBy: "\n")
        #expect(lines.count >= 3 && lines[1] == removal + ";" && lines[2].contains("Duplicate column"))
        #expect(lines.first != writeFailureMessage(error).components(separatedBy: "\n").first)

        // Of the first step, which leaves something although it failed.
        let undone = UndoneApplyError(
            failedStatement: "FAILED STATEMENT", failedAt: StatementFailure(index: 0, line: nil, error: refused), total: 2,
            failedMayBeApplied: false
        )
        let first = writeFailureMessage(UnfinishedChangeError(remains: remains, removal: removal, cause: undone))
        #expect(first == writeFailureMessage(error) && !first.contains("Nothing was applied"))
    }

    /// "Cancelled" alone would read as if nothing had been changed.
    @Test func saysThatTheStopCameAfterTheStatement() throws {
        let error = UnfinishedChangeError(remains: .completedStep(done: 1, total: 2), removal: nil, cause: DriverError.cancelled)
        #expect(writeFailureMessage(error).contains("1 of 2"))
        let translated = writeFailureMessage(error, namingTheRest: true, bundle: try vietnamese())
        #expect(translated.contains("1 trên 2") && !translated.contains("\n"))
    }

    @Test func saysWhichRowsAreInTheWay() throws {
        let table = TableRef(name: "orders")
        let rules: [RowRequirement.Rule] = [
            .check(condition: "total > 0"), .reference(columns: ["user_id"], table: "users"), .sameKey(column: "code", isRowNumber: true),
        ]
        for rule in rules {
            let error = RowsInTheWayError(requirement: RowRequirement(table: table, tableNow: table, rule: rule, queries: nil))
            let message = writeFailureMessage(error)
            #expect(message.contains("Nothing was changed"))
            #expect(message != writeFailureMessage(error, bundle: try vietnamese()))
        }
    }

    /// An alert or a line below a form shows the message whole.
    @Test func shortensALongList() throws {
        let statements = (1...9).map { "ALTER TABLE t ADD c\($0) VARCHAR(\(String(repeating: "9", count: 400)))" }

        let lines = writeFailureMessage(partial(applied: statements, total: 10), bundle: try vietnamese())
            .components(separatedBy: "\n")

        #expect(lines.filter { $0.hasPrefix("ALTER TABLE") }.count == 5)
        #expect(lines.allSatisfy { $0.count < 200 })
        #expect(lines.last?.contains("4") == true)
    }

    /// The grid keeps the edits that were not applied, and a designer has to
    /// be told which of its changes are missing.
    @Test(arguments: ["en", "vi"])
    func namesTheEditsThatWereNotApplied(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let error = partial(applied: ["UPDATE 1"], total: 9, notRun: (3...9).map { "UPDATE \($0)" })

        let message = writeFailureMessage(error, namingTheRest: true, bundle: bundle)

        let lines = message.components(separatedBy: "\n")
        let labels = language == "vi" ? ["Đã áp dụng:", "Lỗi:", "Chưa chạy:"] : ["Applied:", "Failed:", "Not run:"]
        #expect(lines[1...4] == [labels[0], "UPDATE 1", labels[1], "FAILED STATEMENT"])
        #expect(lines[5...10] == [labels[2], "UPDATE 3", "UPDATE 4", "UPDATE 5", "UPDATE 6", "UPDATE 7"])
        #expect(lines.last?.contains("2") == true)
        #expect(lines.first == writeFailureMessage(error, bundle: bundle).components(separatedBy: "\n").first)
        #expect(!writeFailureMessage(error, bundle: bundle).contains("UPDATE 3"))
    }

    /// Without an answer from the server the failed edit can have been saved.
    @Test(arguments: ["en", "vi"])
    func saysThatALostAnswerLeavesTheEditOpen(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let note = language == "vi" ? "có thể đã được áp dụng" : "may have been applied"

        let lost = partial(applied: ["UPDATE 1"], total: 2, error: .connectionFailed("timed out"), mayBeApplied: true)
        #expect(writeFailureMessage(lost, namingTheRest: true, bundle: bundle).contains(note))
        let refused = partial(applied: ["UPDATE 1"], total: 2)
        #expect(!writeFailureMessage(refused, namingTheRest: true, bundle: bundle).contains(note))
    }

    /// The first edit of a save fails with its own error, since none stays
    /// applied for certain. A transaction that lost its connection is undone.
    @Test(arguments: ["en", "vi"])
    func saysThatTheFirstEditMayHaveBeenApplied(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let note = language == "vi" ? "có thể đã được áp dụng" : "may have been applied"
        let lost = DriverError.connectionFailed("timed out")
        let dynamoDB = ExternalToolFixture.session(driver: .dynamodb, isProduction: false, transactions: false)

        let message = gridWriteFailureMessage(lost, on: dynamoDB, bundle: bundle)

        #expect(message.hasPrefix(lost.localizedDescription))
        #expect(message.contains(note))
        #expect(gridWriteFailureMessage(refused, on: dynamoDB, bundle: bundle) == refused.localizedDescription)
        let sqlite = ExternalToolFixture.session(driver: .sqlite, isProduction: false)
        #expect(gridWriteFailureMessage(lost, on: sqlite, bundle: bundle) == lost.localizedDescription)
    }

    /// An error that already says so is not followed by the same in other
    /// words.
    @Test(arguments: [DriverError.writeOutcomeUnknown, .writeOutcomeUnknownAfterServerError])
    func saysOnceThatTheOutcomeIsUnknown(unknown: DriverError) {
        let dynamoDB = ExternalToolFixture.session(driver: .dynamodb, isProduction: false, transactions: false)
        let second = partial(applied: ["UPDATE 1"], total: 2, error: unknown, mayBeApplied: true)

        #expect(gridWriteFailureMessage(unknown, on: dynamoDB) == unknown.localizedDescription)
        let message = gridWriteFailureMessage(second, on: dynamoDB)
        #expect(message.contains(unknown.localizedDescription))
        #expect(!message.contains("may have been applied"))
    }

    @Test func translatesTheTransactionErrors() throws {
        let bundle = try vietnamese()
        let errors: [any Error] = [
            TransactionControlRefused(line: 3), TransactionEndedByServer(cause: refused),
            OpenTransactionLost(cause: refused), OpenTransactionRefusal.openedElsewhere, OpenTransactionRefusal.standsAlone,
            OpenTransactionRefusal.schemaChange, OpenTransactionRefusal.schemaChangeWithoutAutocommit,
            OpenTransactionRefusal.statementMayCommit(line: 3),
            OpenTransactionRefusal.statementMayCommitWithoutAutocommit(line: 3), OpenTransactionRefusal.accountChange,
        ]
        for error in errors {
            #expect(writeFailureMessage(error, bundle: bundle) != writeFailureMessage(error))
        }
        #expect(writeFailureMessage(errors[1], bundle: bundle).contains("Duplicate column"))
        #expect(writeFailureMessage(errors[2], bundle: bundle).contains("Duplicate column"))
    }

    /// The banner of a designer on MySQL must not promise that a schema
    /// change waits for the commit.
    @Test func openTransactionNoteFollowsTheEngine() throws {
        let bundle = try vietnamese()
        let joins = openTransactionNote(.postgres, changesSchema: true, bundle: bundle)
        let refuses = openTransactionNote(.mysql, changesSchema: true, bundle: bundle)

        #expect(openTransactionNote(.mysql, changesSchema: false, bundle: bundle) == joins)
        #expect(refuses != joins)
        #expect(joins != openTransactionNote(.postgres, changesSchema: true))
        #expect(refuses != openTransactionNote(.mysql, changesSchema: true))
    }

    /// A libSQL server puts "SQLite error: " before the same words.
    @Test(arguments: ["en", "vi"])
    func saysWhatToDoAboutABrokenView(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let advice = language == "vi" ? "hãy sửa hoặc xóa nó rồi thử lại." : "repair or remove it, then try again."
        for message in ["error in view v: no such table: main.gone", "SQLite error: error in trigger tr: no such column: gone"] {
            let error = DriverError.queryFailed(message: message, code: 1)
            let lines = writeFailureMessage(error, bundle: bundle).components(separatedBy: "\n")
            #expect(lines.count == 2 && lines.first == error.localizedDescription)
            #expect(lines.last?.hasSuffix(advice) == true)
        }
        // These worked until the change that was refused.
        for message in ["error in view v after drop column: no such column: a", "error in view v after rename: no such column: a"] {
            let error = DriverError.queryFailed(message: message, code: 1)
            #expect(writeFailureMessage(error, bundle: bundle) == error.localizedDescription)
        }
    }

    @Test func keepsTheServersOwnError() {
        #expect(writeFailureMessage(refused) == refused.localizedDescription)
    }

    /// Foundation describes a `CancellationError` by its Swift type name.
    @Test func aCancelledTaskReadsAsACancelledStatement() {
        #expect(writeFailureMessage(CancellationError()) == DriverError.cancelled.localizedDescription)
    }

    @Test func importMessageCountsTheRowsThatStay() throws {
        let bundle = try vietnamese()
        let failure = CSVImporter.Failure(line: 102, lastLine: 201, message: "refused")

        let message = WorkspaceViewModel.importMessage(
            for: CSVImporter.Result(insertedRows: 100, failure: failure), bundle: bundle
        )

        for part in ["102", "201", "refused", "100"] { #expect(message.contains(part)) }
        #expect(message.contains("Nhập thất bại"))
    }

    @Test func importMessageTranslatesTheRowsOfAStatementThatFailedPartway() throws {
        let failure = CSVImporter.Failure(line: 102, lastLine: 201, message: "refused", cause: .failedPartway(maximum: 99))
        let result = CSVImporter.Result(insertedRows: 100, failure: failure)

        let lines = WorkspaceViewModel.importMessage(for: result, bundle: try vietnamese()).components(separatedBy: "\n")

        #expect(lines.count == 3)
        #expect(lines[2].hasPrefix("Bộ máy lưu trữ của bảng này"))
        #expect(lines[2].contains("từ dòng 102 đến dòng 201"))
        #expect(lines[2].contains("nhiều nhất là 99 dòng"))
    }

    /// Neither says that nothing was imported or that all was undone, next to
    /// rows that stay.
    @Test func importMessageTranslatesWhatEndedAnImportThatKeepsRows() throws {
        func text(_ failure: CSVImporter.Failure) throws -> String {
            WorkspaceViewModel.importMessage(for: .init(insertedRows: 100, failure: failure), bundle: try vietnamese())
        }
        #expect(try text(.init(line: nil, message: "changed", kind: .fileChanged)) == """
            Nhập thất bại: Tệp đã thay đổi sau khi được chọn. Hãy chọn lại tệp để nhập.
            Số dòng đã nhập trước đó và vẫn còn trong bảng: 100
            """)
        #expect(try text(.init(line: 102, message: "deadlock", kind: .endedOpenTransaction)) == """
            Nhập thất bại tại dòng 102: deadlock
            Số dòng đã nhập trước đó và vẫn còn trong bảng: 100
            Giao dịch đang mở đã kết thúc, nên các thay đổi của giao dịch đó trong những bảng hỗ trợ giao dịch đã bị hoàn tác.
            """)
    }

    /// What the user's transaction had done to the rows is undone as well.
    @Test func importMessageDoesNotCallTheRowsOfALostTransactionUnchanged() throws {
        let failure = CSVImporter.Failure(line: 102, message: "deadlock", kind: .endedOpenTransaction)
        let text = try WorkspaceViewModel.importMessage(
            for: .init(insertedRows: 0, failure: failure), mode: .update(key: ["id"]), bundle: ExternalToolFixture.english()
        )
        #expect(text == """
            Import failed at line 102: deadlock
            Nothing was imported.
            The transaction that was open has ended, so its changes in tables that support transactions were undone.
            """)
    }

    /// No COMMIT was sent, so the rows are there for certain.
    @Test func importMessageSaysThatALostConnectionLeftTheRows() throws {
        let failure = CSVImporter.Failure(line: nil, message: "connection lost")
        let text = try WorkspaceViewModel.importMessage(
            for: .init(insertedRows: 0, failure: failure), mode: .replace, bundle: ExternalToolFixture.english()
        )
        #expect(text == """
            Import failed: connection lost
            Nothing was imported.
            The rows that were in the table before are unchanged.
            """)
    }

    @Test func importMessageNamesTheOneLineOfARolledBackImport() throws {
        let bundle = try vietnamese()
        let failure = CSVImporter.Failure(line: 5, message: "refused")

        let failed = WorkspaceViewModel.importMessage(
            for: CSVImporter.Result(insertedRows: 0, failure: failure), bundle: bundle
        )
        let succeeded = WorkspaceViewModel.importMessage(
            for: CSVImporter.Result(insertedRows: 7, failure: nil), bundle: bundle
        )

        #expect(failed == "Nhập thất bại tại dòng 5: refused\nKhông có dòng nào được nhập.")
        #expect(succeeded.contains("7"))
    }

    /// Rows that were sent and not confirmed would be stored twice when the
    /// file is imported again.
    @Test func importMessageSaysWhatMayBeInTheTable() throws {
        func text(_ inserted: Int, _ failure: CSVImporter.Failure) throws -> String {
            try WorkspaceViewModel.importMessage(
                for: .init(insertedRows: inserted, failure: failure), bundle: ExternalToolFixture.english()
            )
        }
        #expect(try text(200, .init(line: 202, lastLine: 301, message: "closed", cause: .unanswered)) == """
            Import failed between lines 202 and 301: closed
            Rows imported before it that stay in the table: 200
            The rows from line 202 to line 301 may be in the table too. Check before you import the file again.
            """)
        #expect(try text(0, .init(line: 2, lastLine: 101, message: "refused", cause: .failedPartway(maximum: 99))) == """
            Import failed between lines 2 and 101: refused
            This table's storage engine keeps the rows of a statement that fails partway, so the rows from line 2 to line 101 may be in the table too, at most 99 of them. Check before you import the file again.
            """)
        #expect(try text(0, .init(line: nil, message: "closed", cause: .unanswered)) == """
            Import failed: closed
            No answer came while the rows were being saved, so the table may hold all of them or none. Check before you import the file again.
            """)
        #expect(try text(200, .init(line: nil, message: "", cause: .stopped)) == """
            Import stopped.
            Rows imported before it that stay in the table: 200
            """)
        #expect(try text(0, .init(line: 7, message: "", cause: .stopped)) == """
            Import stopped.
            The rows from line 7 to line 7 may be in the table too. Check before you import the file again.
            """)
        #expect(try text(0, .init(line: nil, message: "", cause: .stopped)) == "Import stopped.\nNothing was imported.")
    }

    @Test func importMessageCountsWhatHappenedToTheRowsThatWereThere() throws {
        func text(_ changes: CSVImporter.Changes, _ language: Bundle) -> String {
            WorkspaceViewModel.importMessage(
                for: .init(insertedRows: 3, failure: nil, changes: changes), mode: .replace, bundle: language
            )
        }
        let english = try ExternalToolFixture.english()
        #expect(text(.init(updated: 6), english) == "Rows added: 3. Rows updated: 6.")
        #expect(text(.init(skipped: 6), try vietnamese()) == "Đã thêm: 3 dòng. Đã bỏ qua: 6 dòng.")
        #expect(text(.init(removed: 6), english) == "Rows deleted: 6. Rows added: 3.")
        #expect(text(.init(updated: 6, isCounted: false), english)
            == "The import is complete. The server did not say how many rows it changed.")
        #expect(text(.init(updated: 6, leftOut: 2), english).hasSuffix("as a trigger or rule can make it: 2."))
    }

    /// Each failure says that the rows are as they were, or that nobody knows.
    @Test func importMessageSaysWhatBecameOfTheRowsThatWereThere() throws {
        func text(_ failure: CSVImporter.Failure) throws -> String {
            WorkspaceViewModel.importMessage(
                for: .init(insertedRows: 0, failure: failure), mode: .replace, bundle: try ExternalToolFixture.english()
            )
        }
        #expect(try text(.init(line: 2, lastLine: 5, message: "", kind: .duplicateKey)) == """
            Lines 2 and 5 of the file have the same key, so it is not clear which one counts. Correct the file and choose it again.
            Nothing was imported.
            The rows that were in the table before are unchanged.
            """)
        #expect(try text(.init(line: 7, message: "refused")).hasSuffix("before are unchanged."))
        #expect(try text(.init(line: nil, message: "closed", cause: .unanswered)) == """
            Import failed: closed
            No answer came while the import was being saved, so either all of it was saved or nothing. Check before you import the file again.
            """)
        let bundle = try vietnamese()
        for error: any Error in [
            CSVImporter.MissingKeyValue(line: 3, column: "code"), CSVImporter.ModeNeedsTransactions(),
            CSVImporter.TableChangedDuringImport(), RepeatedHourError(column: "at", value: "2024-10-27T02:30:00.000"),
            RepeatedHourError(column: "at", value: "2024-10-27T00:30:00Z", line: 3), TimeZoneChangedError(),
            TimeZoneChangedError(zone: "Europe/Berlin"),
        ] {
            let message = writeFailureMessage(error, bundle: bundle)
            #expect(message != writeFailureMessage(error, bundle: try ExternalToolFixture.english()))
        }
        for bundle in [bundle, try ExternalToolFixture.english()] {
            let known = writeFailureMessage(TimeZoneChangedError(zone: "Europe/Berlin"), bundle: bundle)
            #expect(known.contains("SET time_zone = 'Europe/Berlin'"), "\(known)")
        }
    }
}
