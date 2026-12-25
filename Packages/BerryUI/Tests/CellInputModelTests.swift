import AppKit
import BerryDriverKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// The input that opens at a cell.
@MainActor
@Suite("Cell inputs in the grid", .serialized)
struct CellInputModelTests {
    /// Takes every answer and remembers it.
    @MainActor
    private final class Answers {
        var all: [CellInputModel.Answer] = []
        var refusal: String?

        func model(
            _ input: CellInput, _ opened: String?, isUnset: Bool = false, takesNull: Bool = true, defaultName: String? = nil
        ) -> CellInputModel {
            CellInputModel(column: "c", input: input, opened: opened, isUnset: isUnset, takesNull: takesNull, defaultName: defaultName) {
                self.all.append($0)
                return self.refusal
            }
        }
    }

    // MARK: List

    @Test func aListHoldsTheValuesInTheirOrder() {
        let answers = Answers()
        let mood = CellInput.choice(["sad", "ok", "NULL"])
        let stored = answers.model(mood, "ok")
        #expect(stored.choices.map(\.label) == ["sad", "ok", "NULL", "NULL"])
        #expect(stored.choices.map(\.isCurrent) == [false, true, false, false] && stored.marked == 1)
        let null = answers.model(mood, nil, takesNull: false)
        #expect(null.choices.map(\.label) == ["sad", "ok", "NULL"] && !null.choices.contains(where: \.isCurrent))
        let new = answers.model(.boolean, nil, isUnset: true, defaultName: "DEFAULT")
        #expect(new.choices.map(\.label) == ["true", "false", "NULL", "DEFAULT"])
        #expect(new.choices.map(\.isCurrent) == [false, false, false, true])
    }

    @Test func theCurrentValueIsNoEdit() {
        let answers = Answers()
        #expect(answers.model(.boolean, "true").accept() && answers.model(.boolean, nil).accept())
        #expect(answers.model(.boolean, nil, isUnset: true, defaultName: "DEFAULT").accept())
        #expect(answers.model(.boolean, "true").finish())
        #expect(answers.all.isEmpty)
    }

    @Test func aSearchMarksTheFirstMatch() {
        let answers = Answers()
        let model = answers.model(.choice((1...20).map { "Value \($0)" }), "Value 3", takesNull: false)
        #expect(model.isSearchable)
        model.search = "value 1"
        #expect(model.choices.count == 11 && model.marked == 0)
        model.move(by: 1)
        model.move(by: 1)
        #expect(model.accept() && answers.all == [.text("Value 11")])
        model.search = "nothing"
        #expect(model.choices.isEmpty && !model.accept())
        model.search = ""
        model.move(by: -1)
        #expect(model.marked == 0)
    }

    // MARK: Text and calendar

    @Test func aDayFromTheCalendarKeepsTheTime() throws {
        let answers = Answers()
        let model = answers.model(.timestamp(.local), "2024-12-31T23:59:58.123456Z")
        #expect(model.text == "2024-12-31T23:59:58.123456" && model.isOnCalendar)
        #expect(model.finish() && answers.all.isEmpty)
        model.shownDay = try #require(CellInputModel.calendar.date(byAdding: .day, value: 1, to: model.shownDay))
        #expect(model.finish() && answers.all == [.text("2025-01-01T23:59:58.123456")])
    }

    @Test func todayIsEnteredWhereThereIsNoValue() {
        let answers = Answers()
        let model = answers.model(.date, nil)
        #expect(model.finish() && answers.all.isEmpty)
        let shown = model.shownDay
        model.enterToday()
        #expect(!model.text.isEmpty && model.finish() && answers.all == [.text(model.text)])
        #expect(model.shownDay == shown)
    }

    @Test(arguments: ["infinity", "0000-00-00", "0044-03-15 BC", "1500-01-01"])
    func whatACalendarCannotShowIsText(text: String) {
        let answers = Answers()
        let model = answers.model(.date, text)
        #expect(!model.isOnCalendar && model.text == text)
        #expect(model.finish() && answers.all.isEmpty)
        model.text = "2024-01-02"
        #expect(model.isOnCalendar && model.finish() && answers.all == [.text("2024-01-02")])
    }

    @Test func aRefusalStaysUntilTheTextChanges() {
        let answers = Answers()
        answers.refusal = "too large"
        let model = answers.model(.time, "10:00:00")
        model.text = "99"
        #expect(!model.finish() && model.problem == "too large")
        model.text = "11:00:00"
        #expect(model.problem == nil)
        answers.refusal = nil
        #expect(model.finish())
    }

    // MARK: Grid

    private static let columns = [
        ColumnInfo(name: "id", declaredType: "integer", isNullable: false, defaultValue: nil, isPrimaryKey: true),
        ColumnInfo(name: "mood", declaredType: "mood", isNullable: false, defaultValue: nil, isPrimaryKey: false),
        ColumnInfo(name: "at", declaredType: "timestamp with time zone", isNullable: true, defaultValue: nil, isPrimaryKey: false),
        ColumnInfo(name: "count", declaredType: "smallint", isNullable: true, defaultValue: nil, isPrimaryKey: false),
        ColumnInfo(name: "note", declaredType: "text", isNullable: true, defaultValue: nil, isPrimaryKey: false),
    ]

    /// A table whose columns have the types of a PostgreSQL one.
    private func with(_ body: @MainActor (TableTabState) async throws -> Void) async throws {
        try await SQLiteGridFixture.with([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, mood TEXT, at TEXT, count INTEGER, note TEXT)",
            "INSERT INTO t VALUES (1, 'ok', '2024-01-02T03:04:05.123456Z', 5, ' a '), (2, 'sad', NULL, NULL, NULL)",
        ]) { fixture in
            let grid = try await fixture.openTable()
            var inputs: [String: ColumnInput] = [:]
            for column in Self.columns {
                let input = CellInput(catalogType: column.declaredType, driver: .postgres, values: column.name == "mood" ? ["sad", "ok"] : nil)
                inputs[column.name] = ColumnInput(input: input, isNullable: column.isNullable)
            }
            grid.staging.open(ChangeSet(table: grid.object.ref, columns: Self.columns), pkColumns: ["id"], inputs: inputs, buffer: grid.buffer)
            try await body(grid)
        }
    }

    @Test func aNumberIsCheckedAgainstItsColumn() async throws {
        try await with { grid in
            for (text, refusal) in [("40000", NumberLimit.Refusal.outOfRange(-32768, 32767)), ("1.5", .notWhole), ("x", .noNumber)] {
                grid.stageEdit(row: 0, column: 3, text: text)
                #expect(grid.pendingCount == 0 && grid.editError == refusal.message(for: text))
            }
            grid.stageEdit(row: 0, column: 3, text: "-7")
            #expect(grid.editError == nil && grid.displayValue(row: 0, column: 3) == .int(-7))
            grid.stageEdit(row: 0, column: 4, text: "00123 ")
            #expect(grid.displayValue(row: 0, column: 4) == .text("00123 "))
        }
    }

    @Test func aMomentIsStagedInUTC() async throws {
        try await with { grid in
            grid.stageEdit(row: 0, column: 2, text: "2024-01-03T03:04:05.123456")
            #expect(grid.displayValue(row: 0, column: 2) == .text("2024-01-03T03:04:05.123456+00:00"))
            grid.stageEdit(row: 0, column: 2, text: "2024-01-02T03:04:05.123456")
            #expect(grid.pendingCount == 0)
        }
    }

    private func openText(_ table: GridTableView, _ row: Int, _ column: Int) throws {
        let open = try #require(table.onOpenCell)
        open(row, column)
    }

    private func open(_ table: GridTableView, _ row: Int, _ column: Int) throws -> CellInputPopover {
        try openText(table, row, column)
        return try #require(CellInputPopover.open)
    }

    @Test func theKeyboardOpensChoosesAndGoesOn() async throws {
        try await with { grid in
            try await GridWindow.show(grid) { window, table in
                let mood = try open(table, 0, 1)
                #expect(mood.belongs(to: window) && GridEditStaging.isEditingCell(in: window))
                #expect(mood.model.allChoices.map(\.label) == ["sad", "ok"])
                #expect(mood.handle(126) && mood.handle(48))
                #expect(grid.displayValue(row: 0, column: 1) == .text("sad"))
                // Tab goes to the next cell, which has an input as well.
                try await GridWindow.untilShown { CellInputPopover.open?.model.column == "at" }
                let at = try #require(CellInputPopover.open)
                at.model.text = "changed"
                #expect(at.handle(53))
                #expect(CellInputPopover.open == nil && grid.pendingCount == 1 && window.firstResponder === table)
                // A text cell is edited in place.
                try openText(table, 0, 4)
                #expect(CellInputPopover.open == nil && (window.firstResponder as? NSTextView)?.string == " a ")
            }
        }
    }

    @Test func tabGoesFromATextCellToTheOneBesideIt() async throws {
        try await with { grid in
            try await GridWindow.show(grid) { window, table in
                try openText(table, 0, 3)
                let editor = try #require(window.firstResponder as? NSTextView)
                editor.insertText("6", replacementRange: NSRange(location: 0, length: 1))
                editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
                try await GridWindow.untilShown { (window.firstResponder as? NSTextView)?.string == " a " }
                #expect(grid.displayValue(row: 0, column: 3) == .int(6))
                (window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
                try await GridWindow.untilShown { (window.firstResponder as? NSTextView)?.string == "6" }
                (window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
                try await GridWindow.untilShown { CellInputPopover.open?.model.column == "at" }
                CellInputPopover.open?.close(.cancelled)
            }
        }
    }

    @Test func aRefusedNumberStaysAtItsCell() async throws {
        try await with { grid in
            try await GridWindow.show(grid) { window, table in
                try openText(table, 0, 3)
                let editor = try #require(window.firstResponder as? NSTextView)
                editor.insertText("99999", replacementRange: NSRange(location: 0, length: 1))
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                try await GridWindow.untilShown { CellInputPopover.open != nil }
                let input = try #require(CellInputPopover.open)
                #expect(input.model.text == "99999" && input.model.problem == NumberLimit.Refusal.outOfRange(-32768, 32767).message(for: "99999"))
                input.model.text = "99"
                #expect(input.handle(36) && CellInputPopover.open == nil)
                #expect(grid.displayValue(row: 0, column: 3) == .int(99) && grid.editError == nil)
            }
        }
    }

    /// The review has to show what is typed.
    @Test func aReviewTakesTheOpenInputAlong() async throws {
        try await with { grid in
            try await GridWindow.show(grid) { window, table in
                let input = try open(table, 1, 2)
                input.model.text = "2025-05-05 10:00"
                #expect(GridEditStaging.hasUnstagedCellText(in: window))
                var isReviewing = false
                grid.staging.endCellEditing(in: window) { isReviewing = true }
                #expect(isReviewing && CellInputPopover.open == nil)
                #expect(grid.displayValue(row: 1, column: 2) == .text("2025-05-05 10:00+00:00"))
            }
        }
    }

    @Test func aColumnWithoutNullsOffersNone() async throws {
        try await with { grid in
            grid.addInsertRow()
            try await GridWindow.show(grid) { _, table in
                let new = try open(table, 2, 1)
                #expect(new.model.defaultName != nil && !new.model.takesNull)
                new.close(.cancelled)
                let stored = try open(table, 1, 2)
                #expect(stored.model.defaultName == nil && stored.model.takesNull && stored.model.opened == nil)
                stored.close(.cancelled)
                #expect(grid.pendingCount == 0)
                grid.stageDeleteRows([0])
                try openText(table, 0, 1)
                #expect(CellInputPopover.open == nil)
            }
        }
    }
}

@MainActor
@Suite("Cell input pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct CellInputPictures {
    private func write(_ name: String, height: CGFloat, _ model: CellInputModel) async throws {
        try await ViewSnapshot.write("input-\(name)", size: CGSize(width: 270, height: height), settle: .milliseconds(300), CellInputView(model: model, accept: {}, take: { _ in }))
    }

    private func model(
        _ input: CellInput, _ opened: String?, defaultName: String? = nil, typed: String? = nil, problem: String? = nil
    ) -> CellInputModel {
        CellInputModel(column: "delivered_at", input: input, opened: opened, takesNull: true, defaultName: defaultName, typed: typed, problem: problem) { _ in nil }
    }

    @Test func states() async throws {
        try await write("boolean", height: 140, model(.boolean, "true"))
        try await write("choice", height: 320, model(.choice((1...30).map { "STATE_\($0)" }), "STATE_4", defaultName: L("Use DEFAULT")))
        try await write("timestamp", height: 330, model(.timestamp(.moment), "2024-02-29T03:04:05.123456Z", defaultName: L("Use DEFAULT")))
        try await write("infinity", height: 190, model(.timestamp(.local), "infinity"))
        try await write("null-date", height: 320, model(.date, nil))
        let limit = try #require(NumberLimit(catalogType: "smallint", driver: .postgres))
        let problem = NumberLimit.Refusal.outOfRange(-32768, 32767).message(for: "99999")
        try await write("number", height: 160, model(.number(limit), "5", typed: "99999", problem: problem))
    }
}
