import BerryDriverKit
import BerryDriverSQLite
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

    /// `NULL` chosen for a cell of a new row is written, so it wins over the
    /// column's default; a cell nobody touched leaves its column out.
    @Test func setNullAndUseDefaultAreDistinct() async throws {
        let session = session()
        let table = await openTable(on: session)
        table.addInsertRow()
        #expect(table.pendingCount == 0)
        #expect(table.isUnset(row: 2, column: 1))
        table.stageEdit(row: 2, column: 0, text: "3")
        #expect(table.previewStatements(session: session) == [#"INSERT INTO "t" ("id") VALUES (3)"#])

        table.stageNull(row: 2, column: 1)
        #expect(!table.isUnset(row: 2, column: 1))
        #expect(table.displayValue(row: 2, column: 1) == .null)
        #expect(table.previewStatements(session: session) == [#"INSERT INTO "t" ("id", "name") VALUES (3, NULL)"#])
        table.openReview(session: session)
        #expect(try #require(table.staging.review).notes == [0: L("NULL: \("name")")])
        table.staging.review = nil

        table.useDefault(row: 2, column: 1)
        #expect(table.isUnset(row: 2, column: 1))
        #expect(table.previewStatements(session: session) == [#"INSERT INTO "t" ("id") VALUES (3)"#])
        table.openReview(session: session)
        #expect(try #require(table.staging.review).notes == [0: L("DEFAULT: \("name")")])
    }

    /// A row whose only choice is NULL is still a row to save.
    @Test func aNewRowOfNullsIsSaved() async {
        let session = session()
        let table = await openTable(on: session)
        table.addInsertRow()
        table.stageNull(row: 2, column: 1)
        #expect(table.pendingCount == 1)
        #expect(table.previewStatements(session: session) == [#"INSERT INTO "t" ("name") VALUES (NULL)"#])
    }

    /// A stored cell holds a value, so there is no default to go back to.
    @Test func useDefaultChangesNoStoredRow() async {
        let session = session()
        let table = await openTable(on: session)
        table.stageEdit(row: 0, column: 1, text: "edited")
        table.useDefault(row: 0, column: 1)
        #expect(!table.isUnset(row: 0, column: 1))
        #expect(table.displayValue(row: 0, column: 1) == .text("edited"))
        #expect(table.pendingCount == 1)
    }

    /// The notes name every column of the table, also those the grid does
    /// not show, and say `Not set` where the engine has no defaults.
    @Test func notesNameTheColumnsTheStatementLeavesOut() {
        var edits = ChangeSet(
            table: TableRef(name: "t"), pkColumns: ["id"], catalogTypes: ["id": "", "a": "", "hidden": ""]
        )
        edits.stageUpdate(pk: ["id": .int(1)], column: "a", value: .null)
        edits.stageUpdate(pk: ["id": .int(2)], column: "a", value: .text("x"))
        edits.stageDelete(pk: ["id": .int(3)])
        edits.stageInsert(values: ["id": .int(4), "a": .null])
        #expect(StagedEdits.notes(on: edits, columns: ["id", "a"], driver: .postgres) == [
            0: L("NULL: \("a")"), 3: L("NULL: \("a")") + " · " + L("DEFAULT: \("hidden")"),
        ])
        #expect(StagedEdits.notes(on: edits, columns: ["id", "a"], driver: .dynamodb)[3]
            == L("NULL: \("a")") + " · " + L("Not set: \("hidden")"))
        #expect(StagedEdits.summary(of: edits)
            == [L("Rows changed: \(2)"), L("Rows added: \(1)"), L("Rows deleted: \(1)")].joined(separator: " · "))
    }

    /// A session with transactions whose table `t` always holds `(1, 'one')`.
    private func recorded(hold: (@Sendable (String) async -> Void)? = nil) -> (Session, RecordedConnection) {
        let detail = TableDetail(
            ref: TableRef(name: "t"),
            columns: ["id", "name"].map {
                ColumnInfo(name: $0, declaredType: "", isNullable: true, defaultValue: nil, isPrimaryKey: $0 == "id")
            },
            indexes: [], foreignKeys: []
        )
        let connection = RecordedConnection(
            matching: .contains,
            replies: [.rows("SELECT", columns: ["id", "name"], rows: [[.int(1), .text("one")]])],
            hold: hold, tableDetail: detail
        )
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "staging"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: SQLiteDialect(),
            driverDisplayName: "Staging", tunnel: nil, recordHistory: false
        )
        return (session, connection)
    }

    @Test(arguments: [true, false])
    func discardReadsTheRowsOnce(afterRollback: Bool) async throws {
        let (session, connection) = recorded()
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let table = await openTable(on: session)
        let everyRow = try #require(connection.statements.last { $0.hasPrefix("SELECT") })
        let transaction = TransactionController(session: session)
        transaction.onRollback = { [weak table] in table?.transactionRolledBack(session: session) }
        #expect(await transaction.begin(session: session))
        table.stageEdit(row: 0, column: 1, text: "two")
        await table.save(on: session)
        table.stageEdit(row: 0, column: 1, text: "three")
        if afterRollback { #expect(await transaction.rollback(session: session)) }
        #expect(table.pendingCount == 1)
        let before = connection.statements.count { $0 == everyRow }

        table.discardAndReload(session: session)
        await table.buffer.waitUntilFinished()

        #expect(table.pendingCount == 0)
        #expect(connection.statements.count { $0 == everyRow } == before + 1)
    }

    /// A ROLLBACK that waited for a save ends the transaction before the
    /// grid has shown what was saved in it.
    @Test(.timeLimit(.minutes(3)))
    func aRollbackThatWaitedForASaveReachesTheGrid() async throws {
        let held = HeldStatement("'three'")
        let (session, connection) = recorded(hold: held.hold)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let table = await openTable(on: session)
        let everyRow = try #require(connection.statements.last { $0.hasPrefix("SELECT") })
        let transaction = TransactionController(session: session)
        transaction.onRollback = { [weak table] in table?.transactionRolledBack(session: session) }
        #expect(await transaction.begin(session: session))
        table.stageEdit(row: 0, column: 1, text: "three")
        let save = Task { await table.save(on: session) }
        try await until { connection.statements.contains { $0.contains("'three'") } }
        let rollback = Task {
            for try await _ in QueryService.execute("ROLLBACK", on: session, autoLimit: nil, recordHistory: false) {}
        }
        try await until { session.gate.queuedCount == 1 }

        held.release()
        try await rollback.value
        await save.value

        try await until {
            let statements = connection.statements
            return statements.last == everyRow && statements.contains("ROLLBACK")
        }
        await table.buffer.waitUntilFinished()
        #expect(table.applyError == nil)
        #expect(table.staging.savedRowsNote == nil)
    }
}
