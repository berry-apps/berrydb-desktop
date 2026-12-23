import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// A row changes behind the grid's back between the read and the save.
@MainActor
@Suite("Grid save conflicts")
struct GridConflictTests {
    private static let setup = [
        "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, score REAL)",
        "INSERT INTO t VALUES (1, 'one', 1.5), (2, 'two', 2.5)",
    ]

    /// The whole save is undone, the edits stay, and the grid shows what the
    /// row holds now, so a second review saves over it knowingly.
    @Test func aChangedRowIsNotOverwritten() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 1, column: 1, text: "saved with the other")
            grid.stageEdit(row: 0, column: 1, text: "mine")
            try await fixture.behindTheGrid("UPDATE t SET name = 'theirs' WHERE id = 1")

            await grid.save(on: fixture.session)

            #expect(try await fixture.behindTheGrid("SELECT name FROM t ORDER BY id") == [[.text("theirs")], [.text("two")]])
            let message = try #require(grid.applyError)
            for part in ["id = 1", "name", "one", "theirs"] { #expect(message.contains(part), "\(part)") }
            #expect(grid.staging.review == nil)
            #expect(grid.pendingCount == 2)
            #expect(grid.displayValue(row: 0, column: 1) == .text("mine"))
            #expect(grid.buffer.rows[0][1] == .text("theirs"))

            await grid.save(on: fixture.session)
            #expect(grid.applyError == nil)
            #expect(grid.pendingCount == 0)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t ORDER BY id")
                == [[.text("mine")], [.text("saved with the other")]])
        }
    }

    /// A change of a column that was not edited stays, and is no conflict.
    @Test func aChangeOfAnotherColumnIsKept() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "mine")
            try await fixture.behindTheGrid("UPDATE t SET score = 9.5 WHERE id = 1")
            await grid.save(on: fixture.session)
            #expect(grid.applyError == nil)
            #expect(grid.buffer.rows[0] == [.int(1), .text("mine"), .double(9.5)])
        }
    }

    /// Nothing is left to save over, so the sheet stays with the reason and
    /// the edit stays where it was typed. Deleting the row here resolves it.
    @Test func aDeletedRowKeepsItsEditAndCanBeDeletedHereToo() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "mine")
            try await fixture.behindTheGrid("DELETE FROM t WHERE id = 1")
            await grid.save(on: fixture.session)
            #expect(grid.staging.review?.error?.contains("id = 1") == true)
            #expect(grid.pendingCount == 1)
            #expect(grid.displayValue(row: 0, column: 1) == .text("mine"))
            #expect(try await fixture.behindTheGrid("SELECT id FROM t") == [[.int(2)]])

            grid.staging.review = nil
            grid.stageDeleteRows([0])
            await grid.save(on: fixture.session)
            #expect(grid.applyError == nil)
            #expect(grid.pendingCount == 0)
            #expect(grid.buffer.rows == [[.int(2), .text("two"), .double(2.5)]])
            #expect(grid.staging.savedRowsNote == L("Rows to delete that were already gone: \(1)."))
        }
    }

    /// Two edits of one row, one of them of its key, are one statement.
    @Test func theKeyChangesTogetherWithAnotherColumn() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 0, text: "7")
            grid.stageEdit(row: 0, column: 1, text: "seventh")
            #expect(grid.pendingCount == 1)
            await grid.save(on: fixture.session)
            #expect(grid.applyError == nil)
            #expect(grid.buffer.rows[0] == [.int(7), .text("seventh"), .double(1.5)])
        }
    }

    /// The user's own transaction, and what was done in it, outlive the
    /// conflict.
    @Test func aConflictLeavesTheOpenTransactionOpen() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let transaction = TransactionController(session: fixture.session)
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "mine")
            #expect(await transaction.begin(session: fixture.session))
            for sql in ["UPDATE t SET name = 'theirs' WHERE id = 1", "UPDATE t SET name = 'earlier' WHERE id = 2"] {
                for try await _ in QueryService.execute(sql, on: fixture.session) {}
            }
            await grid.save(on: fixture.session)
            #expect(grid.applyError?.contains("theirs") == true)
            #expect(SessionStateTracker.shared.state(for: fixture.session.id).hasOpenTransaction)

            #expect(await transaction.commit(session: fixture.session))
            #expect(try await fixture.behindTheGrid("SELECT name FROM t ORDER BY id") == [[.text("theirs")], [.text("earlier")]])
        }
    }

    /// The sheet shows the condition, names the column it leaves out, and
    /// says that a row may be read again.
    @Test func theReviewShowsWhatIsCompared() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "mine")
            grid.stageEdit(row: 0, column: 2, text: "3.5")
            grid.openReview(session: fixture.session)
            let review = try #require(grid.staging.review)
            #expect(review.statements.map(\.sql) == [
                #"UPDATE "t" SET "name" = 'mine', "score" = 3.5 WHERE "id" = 1 AND "name" = 'one'"#
            ])
            #expect(review.notes == [0: L("Overwritten even if changed since: \("score")")])
            #expect(review.explanation == StagedEdits.checkExplanation(savesTogether: true))
            #expect(StagedEdits.checkExplanation(savesTogether: false) == nil)
        }
    }

    /// The server tells two values apart that look the same here. Comparing
    /// them again would refuse every save of the row, so the next one does
    /// not.
    @Test func aDifferenceThatCannotBeShownIsNotComparedAgain() async throws {
        var changes = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        changes.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("mine"), original: .text("one"))
        let row = SavedRowReader.Row(columns: ["id", "name"], values: [.int(1), .text("one")])
        changes.rebase(pk: ["id": .int(1)], on: row, uncompared: ["name"])
        changes.rebase(pk: ["id": .int(1)], on: row)
        changes.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("again"), original: .text("one"))
        #expect(changes.statements(dialect: SQLiteDriver.dialect) == [#"UPDATE "t" SET "name" = 'again' WHERE "id" = 1"#])
    }

    @Test(arguments: ["en", "vi"])
    func everyReasonIsTranslated(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let reasons: [RowConflictError.Reason] = [
            .changed([.init(column: "name", read: .text("one"), current: .null)]), .indistinguishable(columns: ["name"]),
            .missing, .keyNotUnique(rows: 2), .notUpdated, .notDeleted, .notInserted,
        ]
        let start = language == "vi" ? "Chưa lưu:" : "Not saved:"
        for reason in reasons {
            let error = RowConflictError(table: TableRef(name: "users"), key: ["id": .int(5)], reason: reason)
            let message = writeFailureMessage(error, bundle: bundle)
            #expect(message.hasPrefix(start), "\(message)")
            #expect(message.contains("id = 5"))
            #expect(message.contains("\"users\""))
            #expect(message.hasSuffix(language == "vi" ? "được giữ lại." : "are kept."))
        }
        let explanation = try #require(StagedEdits.checkExplanation(savesTogether: true, bundle: bundle))
        #expect(explanation.hasPrefix(language == "vi" ? "Không lưu" : "Nothing is saved"))
        let deleted = StagedEdits.note(notRead: 0, notFound: 0, alreadyDeleted: 3, bundle: bundle)
        #expect(deleted?.contains("3") == true)
    }
}
