import AppKit
import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import Testing

@testable import BerryUI

@MainActor
@Suite("Grid copy as CSV")
struct GridCopyTests {
    private func buffer() async -> ResultBuffer {
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns([
                ColumnMeta(name: "id", declaredType: "INTEGER"),
                ColumnMeta(name: "name", declaredType: "TEXT"),
            ]))
            continuation.yield(.rows([
                [.int(-1), .text("=HYPERLINK(\"https://example.com\")")],
                [.int(2), .text("＠SUM(A1)")],
            ]))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        return buffer
    }

    @Test func clipboardCSVIsProtected() async throws {
        let text = try #require(GridCopy.text(
            format: .csv, buffer: await buffer(), rowIndexes: [0, 1], tableRef: nil, dialect: nil
        ))
        #expect(text == "id,name\n-1,\"'=HYPERLINK(\"\"https://example.com\"\")\"\n2,\"'＠SUM(A1)\"\n")
    }

    /// Copying rows as CSV and pasting them into another grid stages the
    /// values as they were stored, not with the apostrophe the protection
    /// added.
    @Test func pastingCopiedCSVRestoresTheValues() async throws {
        let source = await buffer()
        let text = try #require(GridCopy.text(
            format: .csv, buffer: source, rowIndexes: [0, 1], tableRef: nil, dialect: nil
        ))
        let state = TableTabState(object: SchemaObject(kind: .table, name: "t"))
        state.buffer.consume(AsyncThrowingStream { $0.finish() })
        await state.buffer.waitUntilFinished()
        state.buffer.seedColumnsIfEmpty(source.columns)
        state.pasteRows(text, removingFormulaProtection: true)
        #expect(state.insertedRows == [
            [.value(.text("-1")), .value(.text("=HYPERLINK(\"https://example.com\")"))],
            [.value(.text("2")), .value(.text("＠SUM(A1)"))],
        ])
    }

    /// The way to duplicate a row. One of its texts has a tab.
    @Test func aCopiedRowIsPastedAsItIs() async throws {
        let types = [("id", "integer"), ("at", "timestamp(3)"), ("day", "datetime(3)"), ("mood", "enum('sad','ok')"), ("note", "text")]
        let source = ResultBuffer()
        let time = Date(timeIntervalSince1970: 1_704_164_645.125)
        var stats = QueryStats(rowsAffected: nil, duration: .zero)
        stats.showsTimestampsInUTC = true
        let inUTC = stats
        source.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns(types.map { ColumnMeta(name: $0.0, declaredType: "") }))
            continuation.yield(.rows([[
                .int(1), .timestamp(time, hasTimezone: true), .timestamp(time, hasTimezone: false), .text("ok"), .text("a\t=b"),
            ]]))
            continuation.yield(.complete(inUTC))
            continuation.finish()
        })
        await source.waitUntilFinished()
        var inputs: [String: ColumnInput] = [:]
        for (name, type) in types { inputs[name] = ColumnInput(catalogType: type, driver: .mysql, isNullable: true) }
        let staging = GridEditStaging()
        staging.open(ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"]), pkColumns: ["id"], inputs: inputs, buffer: source)

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("berrydb-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let text = try #require(GridCopy.text(format: .csv, buffer: source, rowIndexes: [0], tableRef: nil, dialect: nil))
        GridCopy.write(text, formulaProtected: true, to: pasteboard)
        let paste = try #require(GridCopy.pasteText(from: pasteboard))
        staging.pasteRows(paste.text, removingFormulaProtection: paste.formulaProtected)
        #expect(staging.editError == nil)
        #expect(staging.newRows.map(\.cells) == [[
            .value(.int(1)), .value(.text("2024-01-02T03:04:05.125+00:00")), .value(.text("2024-01-02T03:04:05.125")),
            .value(.text("ok")), .value(.text("a\t=b")),
        ]])

        // The same text from another program has a line that is no row.
        GridCopy.write(text, formulaProtected: false, to: pasteboard)
        let foreign = try #require(GridCopy.pasteText(from: pasteboard))
        staging.pasteRows(foreign.text, removingFormulaProtection: foreign.formulaProtected)
        #expect(staging.newRows.count == 1)
        let problem = try #require(staging.editError)
        #expect(problem.contains("id"))
    }

    /// Into a table whose columns have other names, and with a NULL and an
    /// empty text that are no default there. 1.23 of a `FLOAT(5,2)` is read as
    /// another `Double`.
    @Test func aCopiedRowKeepsItsValuesInAnotherTable() async throws {
        func staging(_ names: [String], isNullable: Bool, rows: [[BerryValue]]) async -> (GridEditStaging, ResultBuffer) {
            let buffer = ResultBuffer(), staging = GridEditStaging()
            buffer.consume(AsyncThrowingStream { continuation in
                continuation.yield(.columns(names.map { ColumnMeta(name: $0, declaredType: "") }))
                continuation.yield(.rows(rows))
                continuation.finish()
            })
            await buffer.waitUntilFinished()
            var inputs: [String: ColumnInput] = [:]
            for (name, type) in zip(names, ["int", "datetime(3)", "text", "text", "float(5,2)", "real"]) {
                inputs[name] = ColumnInput(catalogType: type, driver: name == "ratio" ? .sqlserver : .mysql, isNullable: isNullable)
            }
            let key = [names[0]]
            staging.open(ChangeSet(table: TableRef(name: "t"), pkColumns: key), pkColumns: key, inputs: inputs, buffer: buffer)
            return (staging, buffer)
        }
        let time = Date(timeIntervalSince1970: 1_704_164_645.125)
        let number = BerryValue.double(Double(Float(1.23)))
        let (source, buffer) = await staging(["user_id", "at", "status", "note", "price", "ratio"], isNullable: true, rows: [[
            .int(1), .timestamp(time, hasTimezone: false), .null, .text(""), number, number,
        ]])
        let text = try #require(GridCopy.text(format: .csv, buffer: buffer, rowIndexes: [0], tableRef: nil, dialect: nil, in: source))
        #expect(text == "user_id,at,status,note,price,ratio\n1,2024-01-02T03:04:05.125,,\"\",1.23,1.23\n")

        let names = ["id", "t", "s", "n", "p", "ratio"]
        for isNullable in [true, false] {
            let (target, shown) = await staging(names, isNullable: isNullable, rows: [])
            withExtendedLifetime(shown) { target.pasteRows(text, removingFormulaProtection: true) }
            #expect(target.editError == nil)
            #expect(target.newRows.map(\.cells) == [[
                .value(.int(1)), .value(.text("2024-01-02T03:04:05.125")), isNullable ? .explicitNull : .unset, .value(.text("")),
                .value(.decimal("1.23")), .value(.decimal("1.23")),
            ]])
        }
    }

    /// The viewer shows a time as the input does, without the `Z` of the grid.
    @Test func theViewerShowsATimeThatCanBeEdited() async throws {
        let source = ResultBuffer()
        source.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns([ColumnMeta(name: "at", declaredType: "")]))
            continuation.yield(.rows([[.timestamp(Date(timeIntervalSince1970: 0), hasTimezone: false)]]))
            continuation.finish()
        })
        await source.waitUntilFinished()
        let staging = GridEditStaging()
        let input = ColumnInput(catalogType: "datetime", driver: .mysql, isNullable: true)
        staging.open(ChangeSet(table: TableRef(name: "t"), pkColumns: ["at"]), pkColumns: ["at"], inputs: ["at": input], buffer: source)
        let target = try #require(CellTarget.from(buffer: source, row: 0, column: 0, in: staging))
        #expect(target.value == .text("1970-01-01T00:00:00.000"))
        staging.stageEdit(row: 0, column: 0, text: "1970-01-01T00:00:00.000")
        #expect(staging.pendingCount == 0 && staging.editError == nil)
    }

    /// A `TIMESTAMP` of MySQL is shown in UTC, or as the server sent it where
    /// its zone is not known. What is typed and pasted without a zone follows
    /// that, also where no row has a value.
    @Test func aTimestampIsEnteredInTheZoneItIsShownIn() async throws {
        let time = Date(timeIntervalSince1970: 1_704_164_645)
        let input = ColumnInput(catalogType: "timestamp", driver: .mysql, isNullable: true)
        func grid(_ rows: [[BerryValue]], inUTC: Bool, isStopped: Bool = false) async -> (GridEditStaging, ResultBuffer) {
            let buffer = ResultBuffer(), staging = GridEditStaging()
            var stats = QueryStats(rowsAffected: nil, duration: .zero)
            stats.showsTimestampsInUTC = inUTC
            stats.timestampZones = inUTC ? [] : ["Europe/Berlin"]
            let end = stats
            let columns = [ColumnMeta(name: "id", declaredType: ""), ColumnMeta(name: "at", declaredType: "")]
            buffer.consume(AsyncThrowingStream { continuation in
                if !rows.isEmpty {
                    continuation.yield(.columns(columns))
                    continuation.yield(.rows(rows))
                }
                if !isStopped { continuation.yield(.complete(end)) }
                continuation.finish()
            })
            await buffer.waitUntilFinished()
            buffer.seedColumnsIfEmpty(columns)
            staging.open(ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"]), pkColumns: ["id"], inputs: ["at": input], buffer: buffer)
            return (staging, buffer)
        }

        for (inUTC, sent) in [(true, "2024-05-06T07:08:00+00:00"), (false, "2024-05-06T07:08:00")] {
            let (staging, buffer) = await grid([[.int(1), .timestamp(time, hasTimezone: inUTC)], [.int(2), .null]], inUTC: inUTC)
            for row in 0...1 {
                staging.stageEdit(row: row, column: 1, text: "2024-05-06 07:08")
                #expect(staging.editError == nil)
                #expect(staging.displayValue(row: row, column: 1) == .text(sent), "\(inUTC) \(row)")
            }
            #expect(staging.combinedChangeSet()?.timestampZones == (inUTC ? [""] : ["Europe/Berlin"]))
            // The text that is opened for editing is no edit.
            let opened = try #require(CellTarget.from(buffer: buffer, row: 0, column: 1, in: staging))
            #expect(opened.value == .text("2024-01-02T03:04:05.000"))

            let (empty, none) = await grid([], inUTC: inUTC)
            empty.pasteRows("9\t2024-05-06 07:08")
            #expect(empty.newRows.last?.cells.last == .value(.text(sent)), "\(inUTC)")
            let typed = FilterBuilder.Condition(column: "at", op: .greater, value: "2024-05-06 07:08")
            let filter = FilterBuilder.whereClause([typed], dialect: MySQLDialect(), inputs: empty.inputs(of: none.columns))
            #expect(filter.contains("CONVERT_TZ") == inUTC, "\(filter)")

            // What a read says of its times comes last, so one that was
            // stopped has only its rows.
            let rows: [[BerryValue]] = [[.int(1), .null], [.int(2), .timestamp(time, hasTimezone: inUTC)]]
            let (stopped, shown) = await grid(rows, inUTC: inUTC, isStopped: true)
            #expect(shown.stats == nil)
            stopped.stageEdit(row: 0, column: 1, text: "2024-05-06 07:08")
            #expect(stopped.displayValue(row: 0, column: 1) == .text(sent), "\(inUTC)")
            let stoppedFilter = FilterBuilder.whereClause([typed], dialect: MySQLDialect(), inputs: stopped.inputs(of: shown.columns))
            #expect(stoppedFilter == filter)
            #expect(stopped.combinedChangeSet()?.timestampZones == [""])
        }
    }

    /// Rows with a binary value longer than the grid shows are staged with
    /// all of its bytes when they are pasted into another grid.
    @Test func pastingCopiedCSVRestoresBinaryValues() async throws {
        let photo = BerryValue.bytes(Data((0...255).map { UInt8($0) }))
        let columns = [ColumnMeta(name: "id", declaredType: ""), ColumnMeta(name: "photo", declaredType: "")]
        let source = ResultBuffer()
        source.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns(columns))
            continuation.yield(.rows([[.int(1), photo]]))
            continuation.finish()
        })
        await source.waitUntilFinished()
        let text = try #require(GridCopy.text(
            format: .csv, buffer: source, rowIndexes: [0], tableRef: nil, dialect: nil
        ))
        let staging = GridEditStaging(), target = ResultBuffer()
        target.consume(AsyncThrowingStream { $0.finish() })
        await target.waitUntilFinished()
        target.seedColumnsIfEmpty(columns)
        staging.open(
            ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"], catalogTypes: ["id": "int", "photo": "longblob"]),
            pkColumns: ["id"], buffer: target
        )
        staging.pasteRows(text, removingFormulaProtection: true)
        #expect(staging.newRows.last?.cells == [.value(.text("1")), .value(photo)])
    }

    /// The clipboard says whether this app protected the text, so a paste
    /// into a grid removes the apostrophes it added and no others.
    @Test func clipboardMarksProtectedText() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("berrydb-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        GridCopy.write("\"'=1\"", formulaProtected: true, to: pasteboard)
        let marked = try #require(GridCopy.pasteText(from: pasteboard))
        #expect(marked.text == "\"'=1\"")
        #expect(marked.formulaProtected)

        GridCopy.write("[1]", formulaProtected: false, to: pasteboard)
        #expect(GridCopy.pasteText(from: pasteboard)?.formulaProtected == false)

        // Another program writing to the clipboard clears the mark.
        pasteboard.clearContents()
        pasteboard.setString("'=1", forType: .string)
        let foreign = try #require(GridCopy.pasteText(from: pasteboard))
        #expect(foreign.text == "'=1")
        #expect(!foreign.formulaProtected)
    }

    /// A table in a chat reply copies as TSV for a spreadsheet.
    @Test func chatTableCopyIsProtected() {
        let tsv = MarkdownTableView.tsv(header: ["name", "delta"], rows: [["=1+1", "-5"], ["＠x", "-x"]])
        #expect(tsv == "name\tdelta\n'=1+1\t-5\n'＠x\t'-x")
    }

    /// A mail or a document takes the table, a text editor its source.
    @Test func copyAsHTMLPutsATableAndItsSourceOnTheClipboard() async throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("berrydb-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        GridCopy.write("x", formulaProtected: true, to: pasteboard)
        GridCopy.copy(
            format: .html, buffer: await buffer(), rowIndexes: [0, 1], tableRef: nil, dialect: nil, to: pasteboard)
        let table = try #require(pasteboard.string(forType: .string))
        #expect(table.hasPrefix("<table") && table.contains("<tr><th>id</th><th>name</th></tr>"))
        #expect(pasteboard.string(forType: .html) == #"<meta charset="utf-8">"# + table)
        #expect(GridCopy.pasteText(from: pasteboard)?.formulaProtected == false)
    }

    @Test func copyingNoRowsLeavesTheClipboard() async {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("berrydb-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        GridCopy.write("kept", formulaProtected: false, to: pasteboard)
        GridCopy.copy(format: .html, buffer: await buffer(), rowIndexes: [], tableRef: nil, dialect: nil, to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "kept")
        #expect(pasteboard.string(forType: .html) == nil)
    }
}
