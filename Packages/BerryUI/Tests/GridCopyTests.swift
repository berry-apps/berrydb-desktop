import AppKit
import BerryCore
import BerryDriverKit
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
            [.value(.text("id")), .value(.text("name"))],
            [.value(.text("-1")), .value(.text("=HYPERLINK(\"https://example.com\")"))],
            [.value(.text("2")), .value(.text("＠SUM(A1)"))],
        ])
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
}
