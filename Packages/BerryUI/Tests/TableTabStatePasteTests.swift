import BerryCore
import BerryDriverKit
import Testing

@testable import BerryUI

@MainActor
@Suite("TableTabState.pasteRows (paste-into-grid)")
struct TableTabStatePasteTests {
    /// `seedColumnsIfEmpty` only takes effect once the buffer's stream has
    /// completed (empty), matching the real `TableTabState.load()` sequence —
    /// so drive an empty stream through `consume` first, same as production.
    private func makeState(columns: [String]) async -> TableTabState {
        let state = TableTabState(object: SchemaObject(kind: .table, name: "t"))
        let stream = AsyncThrowingStream<ResultEvent, Error> { continuation in
            continuation.finish()
        }
        state.buffer.consume(stream)
        await state.buffer.waitUntilFinished()
        state.buffer.seedColumnsIfEmpty(columns.map { ColumnMeta(name: $0, declaredType: "") })
        return state
    }

    @Test func pastesTSVAsInsertedRows() async {
        let state = await makeState(columns: ["id", "name"])
        state.pasteRows("1\tAlice\n2\tBob")
        #expect(state.insertedRows == [
            [.value(.text("1")), .value(.text("Alice"))],
            [.value(.text("2")), .value(.text("Bob"))],
        ])
    }

    @Test func pastesCSVWhenNoTabPresent() async {
        let state = await makeState(columns: ["id", "name"])
        state.pasteRows("1,Alice\n2,Bob")
        #expect(state.insertedRows == [
            [.value(.text("1")), .value(.text("Alice"))],
            [.value(.text("2")), .value(.text("Bob"))],
        ])
    }

    @Test func emptyFieldIsLeftToTheDefault() async {
        let state = await makeState(columns: ["id", "name"])
        state.pasteRows("1\t")
        #expect(state.insertedRows == [[.value(.text("1")), .unset]])
    }

    /// A cell written by "Copy as CSV" with its formula protection pastes
    /// back as the stored value; an apostrophe before anything else is data.
    @Test func protectedCellsPasteAsTheirValues() async {
        let state = await makeState(columns: ["a", "b", "c"])
        state.pasteRows("\"'=1+1\",\"''-x\",'plain", removingFormulaProtection: true)
        #expect(state.insertedRows == [[.value(.text("=1+1")), .value(.text("'-x")), .value(.text("'plain"))]])
    }

    /// Text this app did not protect keeps every apostrophe: a value such as
    /// `'+84` copied from another program is stored as written.
    @Test func unmarkedTextKeepsItsApostrophes() async {
        let state = await makeState(columns: ["a", "b"])
        state.pasteRows("'+84 90\t'=1")
        #expect(state.insertedRows == [[.value(.text("'+84 90")), .value(.text("'=1"))]])
    }

    @Test func rowWidthIsNormalizedToColumnCount() async {
        let state = await makeState(columns: ["id", "name"])
        state.pasteRows("1\tAlice\tExtra\n2")
        #expect(state.insertedRows == [
            [.value(.text("1")), .value(.text("Alice"))],
            [.value(.text("2")), .unset],
        ])
    }
}
