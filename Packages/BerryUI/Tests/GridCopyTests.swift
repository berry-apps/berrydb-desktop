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
