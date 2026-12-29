import AppKit
import BerryDriverKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// The input that opens at a cell.
@MainActor
@Suite("Cell inputs in the grid", .serialized, .oneKeyboard)
struct CellInputModelTests {
    /// Takes every answer and remembers it.
    @MainActor
    private final class Answers {
        var all: [CellInputModel.Answer] = []
        var refusal: String?
        var today: String {
            let model = model(CellInput(catalogType: "date", driver: .postgres), nil)
            model.enterToday()
            return model.text
        }

        func model(
            _ input: CellInput, _ opened: String?, isUnset: Bool = false, takesNull: Bool = true, defaultName: String? = nil
        ) -> CellInputModel {
            CellInputModel(column: "c", input: input, opened: opened, isUnset: isUnset, takesNull: takesNull, defaultName: defaultName) {
                self.all.append($0)
                return self.refusal
            }
        }
    }

    private static func input(_ type: String) -> CellInput { CellInput(catalogType: type, driver: .postgres) }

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

    /// A label the type got later, or what MySQL stores for a value it did not
    /// know. Return and Tab only leave the cell.
    @Test(arguments: ["new", ""])
    func aValueThatIsNotInTheListIsNoEdit(stored: String) {
        let answers = Answers()
        let model = answers.model(.choice(["sad", "ok"]), stored)
        #expect(model.choices.map(\.label) == ["sad", "ok", stored, "NULL"] && model.marked == 2)
        #expect(model.accept() && model.finish() && answers.all.isEmpty)
        let none = answers.model(.choice(["sad", "ok"]), nil, takesNull: false)
        #expect(none.marked == nil && none.accept() && answers.all.isEmpty)
        none.move(by: 1)
        #expect(none.accept() && answers.all == [.text("sad")])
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
        #expect(model.marked == 2 && model.accept() && answers.all.count == 1)
    }

    // MARK: Text and calendar

    @Test func aDayFromTheCalendarKeepsTheTime() throws {
        let answers = Answers()
        let model = answers.model(Self.input("timestamp without time zone"), "2024-12-31T23:59:58.123456Z")
        #expect(model.text == "2024-12-31T23:59:58.123456" && model.isOnCalendar)
        #expect(model.finish() && answers.all.isEmpty)
        model.shownDay = try #require(CellInputModel.calendar.date(byAdding: .day, value: 1, to: model.shownDay))
        #expect(model.finish() && answers.all == [.text("2025-01-01T23:59:58.123456")])
    }

    @Test func todayIsEnteredWhereThereIsNoValue() {
        let answers = Answers()
        let model = answers.model(Self.input("date"), nil)
        #expect(model.finish() && answers.all.isEmpty)
        let shown = model.shownDay
        model.enterToday()
        #expect(!model.text.isEmpty && model.finish() && answers.all == [.text(model.text)])
        #expect(model.shownDay == shown)
    }

    @Test(arguments: ["infinity", "0000-00-00", "0044-03-15 BC", "1500-01-01"])
    func whatACalendarCannotShowIsText(text: String) {
        let answers = Answers()
        let model = answers.model(Self.input("date"), text)
        #expect(!model.isOnCalendar && model.text == text)
        #expect(model.finish() && answers.all.isEmpty)
        model.text = "2024-01-02"
        #expect(model.isOnCalendar && model.finish() && answers.all == [.text("2024-01-02")])
    }

    @Test func theCalendarStaysWhileADayIsTyped() throws {
        let answers = Answers()
        let model = answers.model(Self.input("date"), "2024-01-02")
        let shown = model.shownDay
        for text in ["2024-01-0", "2024-0", "2"] {
            model.text = text
            #expect(model.isOnCalendar && model.shownDay == shown)
        }
        model.text = "2024-1-3"
        #expect(model.shownDay == CellInputModel.calendar.date(byAdding: .day, value: 1, to: shown))
        let endless = answers.model(Self.input("date"), "infinity")
        endless.text = "infinit"
        #expect(!endless.isOnCalendar && endless.keys?.contains("↑↓") == false)
        endless.text = ""
        #expect(endless.isOnCalendar)
    }

    @Test func everyInputWorksWithoutAMouse() {
        let answers = Answers()
        let timestamp = Self.input("timestamp without time zone")
        func popover(_ model: CellInputModel) -> CellInputPopover { CellInputPopover(model) { _ in } }
        let model = answers.model(timestamp, "2024-01-31T10:00:00", defaultName: "DEFAULT")
        let input = popover(model)
        for (key, text) in [(UInt16(126), "2024-02-01"), (125, "2024-01-31"), (116, "2024-02-29"), (121, "2024-01-29")] {
            #expect(input.handle(key) && model.text == text + "T10:00:00")
        }
        let own: NSEvent.ModifierFlags = [.control, .command]
        #expect(input.handle(17, own, letter: "t") && model.text.hasSuffix("T10:00:00") && answers.all.isEmpty)
        #expect(input.handle(45, own, letter: "n") && input.handle(32, own, letter: "u") && answers.all == [.null, .useDefault])
        for key in ["⌃⌘T", "⌃⌘N", "⌃⌘U", "↑↓"] { #expect(model.keys?.contains(key) == true) }

        let empty = answers.model(timestamp, nil, takesNull: false)
        #expect(popover(empty).handle(125) && empty.text == answers.today)
        #expect(empty.keys?.contains("⌃⌘N") == false && answers.model(.boolean, "true").keys == nil)
    }

    /// The menu has ⌘T, ⌘N, ⇧⌘N and ⇧⌘D, and Shift, Option and Command move
    /// and select in the text.
    @Test func aKeyIsTakenOnlyWithItsModifiers() {
        let answers = Answers()
        let model = answers.model(Self.input("timestamp without time zone"), "2024-01-31T10:00:00", defaultName: "DEFAULT")
        let input = CellInputPopover(model) { _ in }
        let others: [NSEvent.ModifierFlags] = [[], .command, [.command, .shift], .option, .control, [.control, .command, .shift]]
        for modifiers in others {
            for (key, letter) in [(UInt16(17), "t"), (45, "n"), (32, "u"), (2, "d")] {
                #expect(!input.handle(key, modifiers, letter: letter))
            }
            for key in [UInt16(126), 125, 116, 121, 36, 53] where !modifiers.isEmpty { #expect(!input.handle(key, modifiers)) }
        }
        #expect(answers.all.isEmpty && !model.hasChanges)
        // An arrow comes with two flags of its own.
        #expect(input.handle(126, [.numericPad, .function, .capsLock]) && model.hasChanges)
    }

    /// The same keys in the cell beside it must not reach the menu.
    @Test func itsKeysAreTakenWhereTheyHaveNoUse() {
        let answers = Answers()
        for model in [answers.model(Self.input("smallint"), "5", takesNull: false), answers.model(.boolean, "true", defaultName: "DEFAULT")] {
            let input = CellInputPopover(model) { _ in }
            for (key, letter) in [(UInt16(17), "t"), (45, "n"), (32, "u")] {
                #expect(input.handle(key, [.control, .command], letter: letter))
            }
            #expect(!input.handle(3, [.control, .command], letter: "f") && !model.hasChanges)
        }
        #expect(answers.all.isEmpty)
    }

    @Test func anotherDayNeverDropsATime() {
        let answers = Answers()
        let model = answers.model(Self.input("timestamp without time zone"), "2024-01-02T10:00:00.123Z")
        for (typed, text) in [("2024-01-0T10:00:00.123", "2024-01-03T10:00:00.123"), ("2024-01-0310:00", "2024-01-0310:00")] {
            model.text = typed
            model.step(.day, by: 1)
            #expect(model.text == text)
        }
        let empty = answers.model(Self.input("timestamp without time zone"), nil)
        empty.text = "10:00"
        empty.enterToday()
        #expect(empty.text == answers.today + " 10:00")
    }

    @Test func aRefusalStaysUntilTheTextChanges() {
        let answers = Answers()
        answers.refusal = "too large"
        let model = answers.model(Self.input("time without time zone"), "10:00:00")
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
                let values = column.name == "mood" ? ["sad", "ok"] : nil
                inputs[column.name] = ColumnInput(
                    catalogType: column.declaredType, driver: .postgres, values: values, isNullable: column.isNullable
                )
            }
            grid.staging.open(ChangeSet(table: grid.object.ref, columns: Self.columns), pkColumns: ["id"], inputs: inputs, buffer: grid.buffer)
            try await body(grid)
        }
    }

    @Test func aNumberIsCheckedAgainstItsColumn() async throws {
        try await with { grid in
            for (text, refusal) in [("40000", CellInput.Refusal.outOfRange("-32768", "32767")), ("1.5", .notWhole), ("x", .noNumber)] {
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

    @Test func anEmptiedValueIsStagedAsNull() async throws {
        try await with { grid in
            for column in [2, 3] {
                grid.stageEdit(row: 0, column: column, text: "")
                #expect(grid.displayValue(row: 0, column: column) == .null && grid.editError == nil)
            }
            grid.stageEdit(row: 0, column: 1, text: "")
            #expect(grid.displayValue(row: 0, column: 1) == nil && grid.editError == CellInput.Refusal.empty.message(for: ""))
            grid.stageEdit(row: 0, column: 4, text: "")
            #expect(grid.displayValue(row: 0, column: 4) == .text(""))
        }
    }

    /// The same text is the same value however it gets into a row.
    @Test func aPastedValueIsReadLikeATypedOne() async throws {
        try await with { grid in
            let texts = ["ok", "2025-01-05 10:00", "7", " a "]
            grid.pasteRows("3\t" + texts.joined(separator: "\t"))
            grid.addInsertRow()
            for (index, text) in texts.enumerated() { grid.stageEdit(row: 3, column: index + 1, text: text) }
            for column in 1...4 { #expect(grid.displayValue(row: 2, column: column) == grid.displayValue(row: 3, column: column)) }
            #expect(grid.displayValue(row: 2, column: 2) == .text("2025-01-05T10:00:00+00:00"))
        }
    }

    @Test(arguments: [("ok\t3/4/2024\t7", "at"), ("ok\t\t70000", "count"), ("OK\t\t7", "mood")])
    func aPastedValueItsColumnCannotTakeRefusesThePaste(row: String, column: String) async throws {
        try await with { grid in
            grid.pasteRows("3\tok\t2024-03-04\t7\n4\t" + row)
            #expect(grid.insertedRows.isEmpty && grid.pendingCount == 0)
            #expect(grid.editError?.contains("2") == true && grid.editError?.contains(column) == true)
        }
    }

    @Test func aRefusalNamesWhatIsKeptBeforeThePoint() {
        #expect(CellInput.Refusal.tooPrecise(-2).message(for: "1250").contains("100."))
    }

    /// A word that is no literal, over a value that is one.
    @Test func infinityTakesThePlaceOfANumber() async throws {
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns(["id", "v"].map { ColumnMeta(name: $0, declaredType: "") }))
            continuation.yield(.rows([[.int(1), .double(1.5)]]))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        let staging = GridEditStaging()
        let input = ColumnInput(catalogType: "double precision", driver: .postgres, isNullable: true)
        staging.open(ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"]), pkColumns: ["id"], inputs: ["v": input], buffer: buffer)
        staging.stageEdit(row: 0, column: 1, text: "Infinity")
        #expect(staging.displayValue(row: 0, column: 1) == .text("Infinity") && staging.editError == nil)
    }

    private func openText(_ table: GridTableView, _ row: Int, _ column: Int) throws {
        let open = try #require(table.onOpenCell)
        open(row, column)
    }

    private func open(_ table: GridTableView, _ row: Int, _ column: Int) throws -> CellInputPopover {
        try openText(table, row, column)
        return try #require(CellInputPopover.open)
    }

    /// A double click on a header has a column and no row.
    @Test func aDoubleClickOpensTheInputOfACellAndNoneForAHeader() async throws {
        final class ClickedTable: NSTableView {
            var clicked = -1
            override var clickedRow: Int { clicked }
            override var clickedColumn: Int { 1 }
        }
        try await with { grid in
            let coordinator = DataGridView.Coordinator()
            let table = ClickedTable(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
            let window = NSWindow(contentRect: table.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = table
            defer { window.contentView = nil }
            table.dataSource = coordinator
            table.delegate = coordinator
            coordinator.tableView = table
            coordinator.parent = DataGridView(buffer: grid.buffer, isEditable: true, staging: grid.staging)
            coordinator.sync(buffer: grid.buffer, columns: grid.buffer.columns, rowCount: grid.buffer.rowCount)

            coordinator.openClickedCell()
            #expect(CellInputPopover.open == nil)
            table.clicked = 0
            coordinator.openClickedCell()
            let input = try #require(CellInputPopover.open)
            #expect(input.model.column == "mood")
            input.close(.cancelled)
        }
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
                #expect(table.lastColumn == 2)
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
                #expect(input.model.text == "99999" && input.model.problem == CellInput.Refusal.outOfRange("-32768", "32767").message(for: "99999"))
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
                #expect(grid.displayValue(row: 1, column: 2) == .text("2025-05-05T10:00:00+00:00"))
            }
        }
    }

    /// A click elsewhere closes the input, and what is typed next belongs
    /// there.
    @Test func aClickElsewhereKeepsTheKeyboard() async throws {
        try await with { grid in
            try await GridWindow.show(grid) { window, table in
                let input = try open(table, 1, 2)
                input.model.text = "2025-05-05"
                let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
                window.contentView?.addSubview(editor)
                #expect(window.makeFirstResponder(editor))
                input.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
                #expect(CellInputPopover.open == nil && window.firstResponder === editor)
                #expect(grid.displayValue(row: 1, column: 2) == .text("2025-05-05T00:00:00+00:00"))
                #expect(window.makeFirstResponder(nil))
                try open(table, 1, 2).close(.accepted)
                #expect(window.firstResponder === table)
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
        try await write("unlisted", height: 160, model(.choice(["sad", "ok"]), ""))
        let moment = CellInput(catalogType: "timestamp with time zone", driver: .postgres)
        let local = CellInput(catalogType: "timestamp without time zone", driver: .postgres)
        try await write("offset", height: 220, model(CellInput(catalogType: "time with time zone", driver: .postgres), "10:00:00+07:00"))
        let typed = "Jan 5 2025"
        let refusal = CellInput.Refusal.notTemporal(example: "2025-01-31 14:30:00").message(for: typed)
        try await write("refused-date", height: 440, model(local, nil, defaultName: L("Use DEFAULT"), typed: typed, problem: refusal))
        try await write("timestamp", height: 400, model(moment, "2024-02-29T03:04:05.123456Z", defaultName: L("Use DEFAULT")))
        let precise = "2024-12-31 23:59:59.999"
        let server = CellInput(catalogType: "datetime", driver: .sqlserver)
        let between = CellInput.Refusal.betweenTicks.message(for: precise)
        try await write("between-ticks", height: 460, model(server, nil, typed: precise, problem: between))
        try await write("infinity", height: 220, model(local, "infinity"))
        try await write("null-date", height: 380, model(CellInput(catalogType: "date", driver: .postgres), nil))
        let limit = try #require(NumberLimit(catalogType: "smallint", driver: .postgres))
        let problem = CellInput.Refusal.outOfRange("-32768", "32767").message(for: "99999")
        try await write("number", height: 180, model(.number(limit), "5", typed: "99999", problem: problem))
    }

    /// The rows a foreign key can refer to.
    @Test func references() async throws {
        let target = TableRef(name: "customers")
        let key = ForeignKeyConstraint(
            source: TableRef(name: "orders"), target: target, ordinal: 0,
            pairs: [ForeignKeyConstraint.Pair(column: "customer_id", referencedColumn: "id")], isEnforced: true, isValidated: true
        )
        let columns = [("id", "bigint"), ("name", "text"), ("email", "text")].map {
            ColumnInfo(name: $0.0, declaredType: $0.1, isNullable: true, defaultValue: nil, isPrimaryKey: false)
        }
        let table = try #require(ReferencedTable(key, by: "customer_id", detail: TableDetail(ref: target, columns: columns, indexes: [], foreignKeys: [])))
        let names = ["Anna Nguyen", "Bert de Vries", "Cléo Martin", "Dương Thị Quỳnh Hoa of the long names", "Eve"]
        let rows = names.enumerated().map { ReferencedTable.Row(key: [.int(Int64(48_211 + $0.offset))], shown: [.text($0.element), .text("person\($0.offset)@example.com")]) }
        typealias Answer = @MainActor () async throws -> ReferencedTable.Page
        func show(_ name: String, height: CGFloat, search: String = "", hasTransaction: Bool = false, _ answer: @escaping Answer) async throws {
            let source = ReferenceSource(
                tableName: "customers", table: { table }, rows: { _, _, _, _ in try await answer() }, chosenColumns: { _ in nil },
                choose: { _, _ in }, hasOpenTransaction: { hasTransaction }, pause: .zero
            )
            let input = ColumnInput(catalogType: "bigint", driver: .postgres, isNullable: true)
            let model = CellInputModel(
                column: "customer_id", input: input.input, opened: "48213", takesNull: true,
                references: ReferenceList(source, input: input) { _ in [.int(48_213)] }
            ) { _ in nil }
            if !search.isEmpty { model.search = search }
            try await ViewSnapshot.write("references-\(name)", size: CGSize(width: 360, height: height), settle: .milliseconds(300), CellInputView(model: model, accept: {}, take: { _ in }))
            model.references?.close()
        }
        try await show("first", height: 300) { ReferencedTable.Page(rows: rows, hasMore: true) }
        try await show("name", height: 200, search: "ann", hasTransaction: true) { ReferencedTable.Page(rows: Array(rows.prefix(1))) }
        try await show("no-key", height: 170, search: "99") { ReferencedTable.Page() }
        try await show("timeout", height: 190, search: "x") { throw SideReadTimedOut() }
        try await show("refused", height: 190, search: "12") { throw DriverError.queryFailed(message: "permission denied for table customers", code: nil) }
        try await show("searching", height: 170, search: "ann") {
            try await Task.sleep(for: .seconds(3_600))
            return ReferencedTable.Page()
        }
    }
}
