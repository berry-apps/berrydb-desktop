import AppKit
import BerryDriverKit
import BerryDriverTestKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Undo and redo of the edits staged on a grid.
@MainActor
@Suite("Grid undo", .oneKeyboard)
struct GridUndoTests {
    private static let setup = [
        "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, note TEXT)",
        "INSERT INTO t VALUES (1, 'one', NULL), (2, 'two', 'b'), (3, 'three', 'c')",
    ]

    /// Everything a grid shows and saves of what is staged on it.
    private struct Shown: Equatable {
        let display: [Int: [Int: BerryValue]], deleted: Set<Int>, new: [[NewCell]], statements: [String]

        @MainActor init(_ grid: some EditableGrid, _ session: Session) {
            display = grid.pendingDisplay
            deleted = grid.deletedRowIndexes
            new = grid.insertedRows
            statements = grid.previewStatements(session: session)
        }
    }

    private func with(
        _ setup: [String] = setup, _ body: @MainActor (SQLiteGridFixture, TableTabState) async throws -> Void
    ) async throws {
        try await SQLiteGridFixture.with(setup) { try await body($0, try await $0.openTable()) }
    }

    // MARK: Steps

    private func undoesEveryStep(of grid: some EditableGrid, _ session: Session) {
        let steps: [(name: String, act: () -> Void)] = [
            (L("Edit Cell"), { grid.stageEdit(row: 0, column: 1, text: "edited") }),
            (L("Edit Cell"), { grid.stageEdit(row: 0, column: 2, text: "noted") }),
            (L("Set NULL"), { grid.stageNull(row: 1, column: 2) }),
            (L("Edit Cell"), { grid.stageEdit(row: 0, column: 1, text: "one") }),
            (L("Add Row"), { grid.addInsertRow() }),
            (L("Edit Cell"), { grid.stageEdit(row: 3, column: 1, text: "new") }),
            (L("Set NULL"), { grid.stageNull(row: 3, column: 1) }),
            (L("Use DEFAULT"), { grid.useDefault(row: 3, column: 1) }),
            (L("Paste \(200) Rows"), { grid.pasteRows((100..<300).map { "\($0)\tpasted" }.joined(separator: "\n")) }),
            (L("Delete \(3) Rows"), { grid.stageDeleteRows([0, 1, 4]) }),
            (L("Revert Row"), { grid.staging.revertRows([0]) }),
            (L("Discard Changes"), { grid.staging.discard() }),
        ]
        var shown = [Shown(grid, session)]
        for step in steps {
            step.act()
            #expect(grid.staging.undoName == step.name)
            shown.append(Shown(grid, session))
            #expect(shown[shown.count - 2] != shown[shown.count - 1])
        }
        for (step, before) in zip(steps, shown).reversed() {
            #expect(grid.staging.undoName == step.name)
            grid.staging.undo()
            #expect(Shown(grid, session) == before)
            #expect(grid.staging.redoName == step.name)
        }
        #expect(grid.pendingCount == 0)
        #expect(grid.staging.undoName == nil)
        for after in shown.dropFirst() {
            grid.staging.redo()
            #expect(Shown(grid, session) == after)
        }
        #expect(grid.staging.redoName == nil)
    }

    @Test func eachActionIsOneStepInATableAndInAResult() async throws {
        try await with { fixture, table in
            undoesEveryStep(of: table, fixture.session)
            let (result, buffer) = await fixture.openResult("SELECT * FROM t")
            undoesEveryStep(of: result, fixture.session)
            withExtendedLifetime(buffer) {}
        }
    }

    @Test func aNewStepEndsRedoAndNoChangeIsNoStep() async throws {
        try await with { _, grid in
            grid.stageEdit(row: 0, column: 1, text: "a")
            grid.stageEdit(row: 0, column: 1, text: "a")
            grid.stageNull(row: 0, column: 2)
            grid.staging.undo()
            #expect(grid.staging.redoName == L("Edit Cell"))
            grid.stageEdit(row: 1, column: 1, text: "b")
            #expect(grid.staging.redoName == nil)
            #expect(grid.pendingCount == 1)
        }
    }

    /// The Review button is on while `canReview` is true.
    @Test func theOriginalTypedBackLeavesNothingToReview() async throws {
        try await with { _, grid in
            grid.stageEdit(row: 0, column: 1, text: "a")
            #expect(grid.canReview)
            grid.stageEdit(row: 0, column: 1, text: "one")
            #expect(!grid.canReview && grid.pendingDisplay.isEmpty)
            grid.staging.undo()
            #expect(grid.displayValue(row: 0, column: 1) == .text("a"))
            grid.staging.undo()
            #expect(!grid.canReview)
        }
    }

    @Test func undoingADeletionBringsTheEditsBack() async throws {
        try await with { fixture, grid in
            grid.stageEdit(row: 0, column: 1, text: "a")
            grid.stageEdit(row: 0, column: 2, text: "b")
            let before = Shown(grid, fixture.session)
            grid.stageDeleteRows([0, 1])
            #expect(grid.pendingDisplay.isEmpty)
            grid.staging.undo()
            #expect(Shown(grid, fixture.session) == before)
        }
    }

    /// Its UPDATE would be sent after its DELETE.
    @Test func aRowToBeDeletedTakesNoEdit() async throws {
        try await with { fixture, grid in
            grid.stageDeleteRows([0])
            grid.stageEdit(row: 0, column: 1, text: "a")
            grid.stageNull(row: 0, column: 1)
            #expect(grid.previewStatements(session: fixture.session) == [#"DELETE FROM "t" WHERE "id" = 1"#])
        }
    }

    @Test func revertCellLeavesTheOtherCells() async throws {
        try await with { _, grid in
            grid.stageEdit(row: 0, column: 1, text: "a")
            grid.stageEdit(row: 0, column: 2, text: "b")
            #expect(grid.staging.originalValue(row: 0, column: 1) == .text("one"))
            #expect(grid.staging.originalValue(row: 0, column: 2) == .null)
            #expect(grid.staging.originalValue(row: 1, column: 1) == nil)
            grid.staging.revertCell(row: 0, column: 1)
            #expect(grid.pendingDisplay == [0: [2: .text("b")]])
            #expect(grid.staging.undoName == L("Revert Cell"))
            grid.staging.undo()
            #expect(grid.pendingDisplay == [0: [1: .text("a"), 2: .text("b")]])
        }
    }

    @Test func eachTabHasItsOwnSteps() async throws {
        try await with { fixture, first in
            let second = try await fixture.openTable()
            first.stageEdit(row: 0, column: 1, text: "first")
            second.stageEdit(row: 0, column: 1, text: "second")
            first.staging.undo()
            #expect(first.pendingCount == 0 && first.staging.undoName == nil)
            #expect(second.displayValue(row: 0, column: 1) == .text("second"))
        }
    }

    /// The blank row of an empty table is nobody's step.
    @Test func anEmptyTableOpensWithNothingToUndo() async throws {
        try await with(["CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"]) { _, grid in
            #expect(grid.insertedRows.count == 1)
            #expect(grid.staging.undoName == nil)
            grid.stageEdit(row: 0, column: 1, text: "a")
            grid.staging.undo()
            #expect(grid.pendingCount == 0 && grid.insertedRows.count == 1)
        }
    }

    @Test func theOldestStepsGoFirst() {
        var history = StagedHistory()
        func staged(_ rows: Int) -> Staged { Staged(newRows: (0..<rows).map { NewRow(number: $0, cells: []) }) }
        for step in 0..<StagedHistory.maxSteps + 5 { history.add("\(step)", from: staged(step), to: staged(step + 1)) }
        var last: Staged?
        while let state = history.undo(from: Staged()) { last = state }
        #expect(last == staged(5))

        history = StagedHistory()
        let half = StagedHistory.maxSize / 2 + 1
        for step in 0..<3 { history.add("\(step)", from: staged(half + step), to: staged(half + step + 1)) }
        let newest = history.undo(from: Staged())
        #expect(newest == staged(half + 2))
        #expect(history.undoName == nil)
    }

    // MARK: Reads and saves

    @Test func aDiscardIsUndoneUntilTheRowsAreReadAgain() async throws {
        try await with { fixture, grid in
            grid.stageEdit(row: 0, column: 1, text: "a")
            grid.discard()
            #expect(grid.pendingCount == 0)
            grid.staging.undo()
            #expect(grid.displayValue(row: 0, column: 1) == .text("a"))
            grid.reload(session: fixture.session)
            await grid.buffer.waitUntilFinished()
            #expect(grid.staging.undoName == nil && grid.staging.redoName == nil && grid.pendingCount == 0)
        }
    }

    /// A step that brought a saved row back would insert it twice.
    @Test func aSaveEndsTheStepsBeforeIt() async throws {
        try await with { fixture, grid in
            grid.stageEdit(row: 0, column: 1, text: "a")
            grid.pasteRows("9\tnine\tx")
            grid.stageEdit(row: 1, column: 1, text: "b")
            grid.staging.undo()
            grid.openReview(session: fixture.session)
            #expect(grid.staging.undoName == nil)
            await grid.staging.commitReview()
            #expect(grid.applyError == nil && grid.buffer.rowCount == 4)
            #expect(grid.staging.undoName == nil && grid.staging.redoName == nil)
            grid.staging.undo()
            grid.staging.redo()
            #expect(grid.pendingCount == 0)
            grid.stageEdit(row: 3, column: 1, text: "c")
            grid.staging.undo()
            #expect(grid.pendingCount == 0 && grid.staging.undoName == nil)
        }
    }

    /// The next save compares with the row the conflict showed, however the
    /// edit came back.
    @Test func anEditBroughtBackAfterAConflictIsSaved() async throws {
        try await with { fixture, grid in
            grid.stageEdit(row: 0, column: 1, text: "mine")
            grid.stageEdit(row: 1, column: 1, text: "other")
            try await fixture.behindTheGrid("UPDATE t SET name = 'theirs' WHERE id = 1")
            await grid.save(on: fixture.session)
            #expect(grid.applyError != nil && grid.pendingCount == 2)
            grid.staging.undo()
            grid.staging.undo()
            #expect(grid.pendingCount == 0)
            grid.staging.redo()
            #expect(grid.staging.originalValue(row: 0, column: 1) == .text("theirs"))
            await grid.save(on: fixture.session)
            #expect(grid.applyError == nil)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t WHERE id < 3 ORDER BY id") == [[.text("mine")], [.text("two")]])
        }
    }

    // MARK: Keyboard

    private func inWindow(_ grid: TableTabState, _ body: @MainActor (NSWindow, GridTableView) async throws -> Void) async throws {
        try await GridWindow.show(grid, body)
    }

    private func untilShown(_ condition: @escaping @MainActor @Sendable () -> Bool) async throws {
        try await GridWindow.untilShown(condition)
    }

    /// Who would get the menu's Undo, as AppKit looks for it.
    private func undoTarget(in window: NSWindow) -> NSResponder? {
        var responder = window.firstResponder
        while let next = responder, !next.responds(to: #selector(GridTableView.undo(_:))) { responder = next.nextResponder }
        return responder
    }

    private func type(_ text: String, in table: GridTableView, row: Int, column: Int) throws -> NSTextView {
        let cell = try #require(table.view(atColumn: column, row: row, makeIfNecessary: true) as? EditableCellField)
        table.window?.makeFirstResponder(cell)
        let editor = try #require(cell.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        return editor
    }

    @Test func theEditMenuNamesTheStep() async throws {
        try await with { _, grid in
            try await inWindow(grid) { window, table in
                window.makeFirstResponder(table)
                #expect(undoTarget(in: window) === table)
                let undo = NSMenuItem(title: "Undo Typing", action: #selector(GridTableView.undo(_:)), keyEquivalent: "z")
                let redo = NSMenuItem(title: "", action: #selector(GridTableView.redo(_:)), keyEquivalent: "Z")
                #expect(!table.validateMenuItem(undo) && undo.title == L("Undo"))
                grid.stageDeleteRows([0, 1, 2])
                #expect(table.validateMenuItem(undo) && undo.title == L("Undo \(L("Delete \(3) Rows"))"))
                table.undo(nil)
                #expect(grid.pendingCount == 0)
                #expect(table.validateMenuItem(redo) && redo.title == L("Redo \(L("Delete \(3) Rows"))"))
            }
        }
    }

    @Test func undoIsAboutTheTextWhileACellIsEdited() async throws {
        try await with { _, grid in
            grid.stageEdit(row: 1, column: 1, text: "staged")
            try await inWindow(grid) { window, table in
                let editor = try type("typed", in: table, row: 0, column: 1)
                #expect(undoTarget(in: window) !== table)
                // The editor of a cell has an undo manager of its own.
                editor.undoManager?.undo()
                #expect(editor.string == "one")
                #expect(grid.pendingCount == 1)
                editor.insertText("typed", replacementRange: NSRange(location: 0, length: 3))
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                try await untilShown { grid.pendingCount == 2 && window.firstResponder === table }
                #expect(undoTarget(in: window) === table)
                table.undo(nil)
                #expect(grid.pendingDisplay == [1: [1: .text("staged")]])
            }
        }
    }

    @Test func anUndoneStepIsScrolledToAndSelected() async throws {
        let rows = (1...400).map { "(\($0), 'n', NULL)" }.joined(separator: ", ")
        try await with([Self.setup[0], "INSERT INTO t VALUES \(rows)"]) { _, grid in
            try await inWindow(grid) { window, table in
                grid.stageEdit(row: 350, column: 1, text: "far")
                table.scrollRowToVisible(0)
                window.makeFirstResponder(nil)
                grid.staging.undo()
                try await untilShown { table.selectedRow == 350 }
                #expect(table.rows(in: table.visibleRect).contains(350))
                #expect(window.firstResponder === table)
            }
        }
    }

    /// The text belongs to the last new row, which moves up when the one
    /// above it is deleted while it is being edited.
    @Test func textInANewRowStaysInItsRow() async throws {
        try await with { _, grid in
            grid.pasteRows("7\tseven\n8\teight\n9\tnine")
            try await inWindow(grid) { window, table in
                _ = try type("edited", in: table, row: 4, column: 1)
                GridEditStaging.endAnyCellEditing(in: window) { grid.stageDeleteRows([3]) }
                try await untilShown { grid.insertedRows.count == 2 }
                #expect(grid.insertedRows.map { $0[1] } == [.value(.text("edited")), .value(.text("nine"))])
            }
        }
    }

    /// The grid is drawn again for many reasons, such as a change in another
    /// row, and what is being typed goes on.
    @Test func drawingTheGridDoesNotEndTyping() async throws {
        try await with { _, grid in
            try await inWindow(grid) { window, table in
                let editor = try type("typ", in: table, row: 0, column: 1)
                grid.stageEdit(row: 0, column: 2, text: "beside")
                grid.stageEdit(row: 1, column: 1, text: "below")
                @MainActor func shown(_ row: Int, _ column: Int) -> String? {
                    (table.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTextField)?.stringValue
                }
                try await untilShown { shown(0, 2) == "beside" && shown(1, 1) == "below" }
                #expect(window.firstResponder === editor)
                editor.insertText("ed", replacementRange: editor.selectedRange())
                window.makeFirstResponder(table)
                try await untilShown { grid.pendingDisplay[0]?[1] == .text("typed") }
                // One that was left as it was shows what it got meanwhile.
                window.makeFirstResponder(table.view(atColumn: 1, row: 2, makeIfNecessary: false))
                grid.stageEdit(row: 2, column: 1, text: "elsewhere")
                grid.stageEdit(row: 2, column: 2, text: "beside")
                try await untilShown { shown(2, 2) == "beside" }
                #expect(shown(2, 1) == "three")
                window.makeFirstResponder(table)
                try await untilShown { shown(2, 1) == "elsewhere" }
            }
        }
    }

    /// A rollback elsewhere has the rows read again while nothing is staged,
    /// and the row that was being edited can be another one then. How often the
    /// grid is drawn while they arrive differs, so this is done several times.
    @Test(arguments: 0..<10)
    func textIsNotStagedOnRowsThatWereReadMeanwhile(_: Int) async throws {
        try await with { fixture, grid in
            try await inWindow(grid) { window, table in
                _ = try type("typed", in: table, row: 0, column: 1)
                try await fixture.behindTheGrid("DELETE FROM t WHERE id = 1")
                grid.reload(session: fixture.session)
                await grid.buffer.waitUntilFinished()
                try await untilShown { table.numberOfRows == 2 && grid.editError != nil }
                #expect(grid.pendingCount == 0)
            }
        }
    }

    /// Sorted the other way there are as many rows, in other places.
    @Test(arguments: 0..<10)
    func textIsNotStagedOnRowsInAnotherOrder(_: Int) async throws {
        try await with { fixture, grid in
            try await inWindow(grid) { _, table in
                _ = try type("typed", in: table, row: 0, column: 1)
                grid.sort(by: "id", ascending: false, session: fixture.session)
                await grid.buffer.waitUntilFinished()
                // The error can be there before the table has all rows again.
                try await untilShown { table.numberOfRows == 3 && grid.editError != nil }
                #expect(grid.pendingCount == 0)
                #expect(table.lastColumn == 1)
            }
        }
    }
}
