import AppKit
import BerryDriverKit
import Testing

@testable import BerryCore
@testable import BerryUI

/// A review opened by a shortcut or a click while a cell is being edited.
@MainActor
@Suite("Grid cell editing", .oneKeyboard)
struct GridCellEditingTests {
    /// Opens a cell of the only row, types `text` over it, if any, and asks
    /// for the review, as Command-S does, which leaves the cell in editing.
    /// `refused` was typed into the number column before that.
    private func reviewWhileTyping(
        _ text: String?, column: Int, after refused: String? = nil, _ check: @MainActor (TableTabState) throws -> Void
    ) async throws {
        try await SQLiteGridFixture.with([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, amount REAL)", "INSERT INTO t VALUES (1, 'one', 1.5)",
        ]) { fixture in
            let state = try await fixture.openTable()
            state.stageEdit(row: 0, column: column == 1 ? 2 : 1, text: "2")
            if let refused {
                state.stageEdit(row: 0, column: 2, text: refused)
                #expect(state.editError != nil)
            }
            let coordinator = DataGridView.Coordinator()
            let tableView = NSTableView()
            coordinator.tableView = tableView
            coordinator.parent = DataGridView(
                buffer: state.buffer, isEditable: true,
                overlay: { row, column in state.displayValue(row: row, column: column) },
                onEdit: { row, column, text in state.stageEdit(row: row, column: column, text: text) }
            )
            coordinator.sync(buffer: state.buffer, columns: state.buffer.columns, rowCount: 1)
            let cell = try #require(
                coordinator.tableView(tableView, viewFor: tableView.tableColumns[column], row: 0) as? EditableCellField
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
                defer: true
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView?.addSubview(cell)
            #expect(window.makeFirstResponder(cell))
            let editor = try #require(cell.currentEditor() as? NSTextView)
            if let text {
                editor.selectAll(nil)
                editor.insertText(text, replacementRange: editor.selectedRange())
            }

            await withCheckedContinuation { asked in
                state.staging.endCellEditing(in: window) {
                    state.openReview(session: fixture.session)
                }
                // After everything the call left for later turns.
                DispatchQueue.main.async { DispatchQueue.main.async { asked.resume() } }
            }
            try check(state)
            withExtendedLifetime(coordinator) {}
        }
    }

    @Test func theReviewHoldsTheTextStillBeingTyped() async throws {
        try await reviewWhileTyping("typed", column: 1) { state in
            let review = try #require(state.staging.review)
            #expect(review.statements.map(\.sql) == [
                #"UPDATE "t" SET "amount" = 2.0, "name" = 'typed' WHERE "id" = 1 AND "name" = 'one'"#
            ])
        }
    }

    /// The text is not a value the column takes. A review without it would
    /// look as if the edit had been accepted.
    @Test func refusedTextOpensNoReview() async throws {
        try await reviewWhileTyping("1e999", column: 2) { state in
            #expect(state.staging.review == nil)
            #expect(state.editError != nil)
            #expect(state.pendingCount == 1)
        }
    }

    /// The refusal is about text that is gone, not about the cell that is
    /// open now.
    @Test func anEarlierRefusalHoldsNoReviewBack() async throws {
        try await reviewWhileTyping(nil, column: 1, after: "1e999") { state in
            let review = try #require(state.staging.review)
            #expect(review.statements.count == 1)
            #expect(state.editError == nil)
        }
    }

    @Test func aReviewWithoutAnOpenCellOpensAtOnce() async throws {
        try await SQLiteGridFixture.with([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES (1, 'one')",
        ]) { fixture in
            let state = try await fixture.openTable()
            state.stageEdit(row: 0, column: 1, text: "changed")
            state.staging.endCellEditing(in: nil) { state.openReview(session: fixture.session) }
            #expect(state.staging.review != nil)
        }
    }
}
