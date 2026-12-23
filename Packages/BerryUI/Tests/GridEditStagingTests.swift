import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("GridEditStaging")
struct GridEditStagingTests {
    /// Rows `(1, 'one')` and `(2, 'two')` of a table whose key is `id`,
    /// unless `keys` says otherwise.
    private func session(keys: Set<String> = ["id"], rows: [[BerryValue]]? = nil) -> Session {
        let detail = TableDetail(
            ref: TableRef(name: "t"),
            columns: ["id", "name"].map {
                ColumnInfo(
                    name: $0, declaredType: "", isNullable: true, defaultValue: nil, isPrimaryKey: keys.contains($0)
                )
            },
            indexes: [], foreignKeys: []
        )
        return Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "staging"),
            connection: PagedConnection(
                columns: ["id", "name"],
                rows: rows ?? [[.int(1), .text("one")], [.int(2), .text("two")]], detail: detail
            ),
            capabilities: Capabilities(), dialect: TestSQLDialect(), driverDisplayName: "Staging", tunnel: nil,
            recordHistory: false
        )
    }

    private func openTable(on session: Session) async -> TableTabState {
        let state = TableTabState(object: SchemaObject(kind: .table, name: "t"))
        state.load(session: session, catalog: SchemaCatalog(session: session))
        await state.buffer.waitUntilFinished()
        while !state.detailLoaded { await Task.yield() }
        return state
    }

    private func openResult(on session: Session) async -> (state: ResultEditState, buffer: ResultBuffer) {
        let sql = "SELECT * FROM t"
        let buffer = ResultBuffer()
        buffer.consume(QueryService.execute(sql, on: session, autoLimit: nil))
        let state = ResultEditState()
        await state.resolve(
            sql: sql, buffer: buffer, objects: [SchemaObject(kind: .table, name: "t")],
            catalog: SchemaCatalog(session: session)
        )
        return (state, buffer)
    }

    /// What is staged on a grid is written by `ChangeSet` alone, changed and
    /// deleted rows first and new rows after them.
    @Test func statementsMatchChangeSet() async {
        let session = session()
        let table = await openTable(on: session)
        table.stageEdit(row: 0, column: 1, text: "it's")
        table.stageDeleteRows([1])
        table.addInsertRow()
        table.stageEdit(row: 2, column: 0, text: "3")

        var expected = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        expected.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("it's"))
        expected.stageDelete(pk: ["id": .int(2)])
        expected.stageInsert(values: ["id": .int(3)])
        #expect(table.staging.statements(dialect: session.dialect) == expected.statements(dialect: session.dialect))
        #expect(table.previewStatements(session: session).count == 3)
    }

    /// The same steps in a table tab and in an editor result stage the same
    /// edits, show the same cells and write the same statements.
    @Test func sharedByTableTabAndResultEdit() async {
        func stage(on grid: some EditableGrid) {
            grid.stageEdit(row: 0, column: 1, text: "edited")
            grid.stageNull(row: 1, column: 1)
            grid.addInsertRow()
            grid.stageEdit(row: 2, column: 0, text: "3")
            grid.pasteRows("4\tpasted")
            grid.stageDeleteRows([1])
        }
        let session = session()
        let table = await openTable(on: session)
        let (result, buffer) = await openResult(on: session)
        stage(on: table)
        stage(on: result)

        #expect(table.previewStatements(session: session) == result.previewStatements(session: session))
        #expect(table.previewStatements(session: session).count == 4)
        for row in 0..<4 {
            for column in 0..<2 {
                #expect(table.displayValue(row: row, column: column) == result.displayValue(row: row, column: column))
            }
            #expect(table.isRowDeleted(row) == result.isRowDeleted(row))
        }
        #expect(table.pendingCount == result.pendingCount)
        withExtendedLifetime(buffer) {}
    }

    /// Without a key there is nothing to write into the WHERE clause.
    @Test func rowsOfATableWithoutAKeyAreNotEdited() async {
        let session = session(keys: [])
        let (result, buffer) = await openResult(on: session)
        #expect(result.canInsert)
        result.stageEdit(row: 0, column: 1, text: "edited")
        result.stageNull(row: 0, column: 1)
        result.stageDeleteRows([1])
        #expect(result.previewStatements(session: session).isEmpty)
        #expect(result.pendingCount == 0)
        #expect(!result.isRowDeleted(1))
        withExtendedLifetime(buffer) {}
    }
}
