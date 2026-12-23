import BerryDriverKit
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("TableTabState")
struct TableTabStateTests {
    @Test func decimalCellRejectsNonNumericText() {
        let original = BerryValue.decimal("10.50")
        for text in ["1--", "1;", "abc", "1,5", "", " 1", "\u{0663}"] {
            #expect(GridEditStaging.parse(text: text, like: original) == nil, "\(text)")
        }
        for text in ["12.75", "-3", ".5", "1e3"] {
            #expect(GridEditStaging.parse(text: text, like: original) == .decimal(text), "\(text)")
        }
    }

    @Test func doubleCellRejectsNonFiniteNumber() {
        let original = BerryValue.double(1.5)
        for text in ["inf", "-Infinity", "nan", "1e999"] {
            #expect(GridEditStaging.parse(text: text, like: original) == nil, "\(text)")
        }
        #expect(GridEditStaging.parse(text: "2.25", like: original) == .double(2.25))
    }

    /// New rows have no original type, so a word `Double` happens to accept
    /// must stay text rather than become a non-finite double.
    @Test func nullCellKeepsNonFiniteWordsAsText() {
        for text in ["nan", "Infinity", "inf", "1e999"] {
            #expect(GridEditStaging.parse(text: text, like: .null) == .text(text), "\(text)")
        }
        #expect(GridEditStaging.parse(text: "7", like: .null) == .int(7))
        #expect(GridEditStaging.parse(text: "7.5", like: .null) == .double(7.5))
    }

    // MARK: Review

    @Test func applyOpensReviewInsteadOfRunning() async throws {
        try await SQLiteGridFixture.with([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES (1, 'one')",
        ]) { fixture in
            let state = try await fixture.openTable()
            state.openReview(session: fixture.session)
            #expect(state.staging.review == nil, "nothing is staged")
            state.stageEdit(row: 0, column: 1, text: "changed")

            state.openReview(session: fixture.session)

            let review = try #require(state.staging.review)
            #expect(review.statements.map(\.sql) == [
                #"UPDATE "t" SET "name" = 'changed' WHERE "id" = 1 AND "name" = 'one'"#
            ])
            #expect(!state.isApplying)
            #expect(state.pendingCount == 1)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t") == [[.text("one")]])

            await review.commit()?.value
            #expect(state.staging.review == nil)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t") == [[.text("changed")]])
        }
    }

    /// A row whose key came from the server is found by reading the table
    /// again, unless that would run a function in the user's filter.
    @Test(arguments: [("id > 0", true), ("abs(id) > 0", false)])
    func theFilterIsRunAgainOnlyWhenItIsKnownToRead(filter: String, isRead: Bool) async throws {
        try await SQLiteGridFixture.with([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES (1, 'one')",
        ]) { fixture in
            let state = try await fixture.openTable()
            state.filterClause = filter
            state.applyFilter(session: fixture.session)
            await state.buffer.waitUntilFinished()
            state.pasteRows("\tadded")

            await state.save(on: fixture.session)

            #expect(state.buffer.rows == [[.int(1), .text("one")], [isRead ? .int(2) : .null, .text("added")]])
            #expect((state.staging.savedRowsNote == nil) == isRead)
            // Without its key the new row cannot be named in a WHERE clause.
            state.stageEdit(row: 1, column: 1, text: "edited")
            #expect((state.pendingCount == 1) == isRead)
            #expect((state.editError == nil) == isRead)
        }
    }
}
