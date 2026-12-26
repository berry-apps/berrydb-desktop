import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Grid edits saved one at a time, as DynamoDB takes them, when one of them
/// is refused. A SQLite file stands in for the server: the session declares
/// the capabilities of the DynamoDB driver, so nothing opens a transaction,
/// and a dialect whose statements SQLite can run.
@MainActor
@Suite("Grid edits without a transaction")
struct PartialGridApplyTests {
    /// Rows a to d. The table refuses the name `bad` and a repeated id.
    private func withTable(_ body: @MainActor (Session) async throws -> Void) async throws {
        let path = NSTemporaryDirectory() + "berrydb-partial-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path)
        for sql in [
            "CREATE TABLE t (id TEXT PRIMARY KEY, name TEXT CHECK (name <> 'bad'))",
            "INSERT INTO t VALUES ('a', 'old'), ('b', 'old'), ('c', 'old'), ('d', 'old')",
        ] {
            for try await _ in connection.execute(sql) {}
        }
        let session = Self.session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await body(session)
        await connection.close()
    }

    private static func session(on connection: any DriverConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .dynamodb, name: "partial"),
            connection: connection, capabilities: DynamoDBDriver.capabilities, dialect: TestSQLDialect(transactions: .none),
            driverDisplayName: DynamoDBDriver.displayName, tunnel: nil, recordHistory: false
        )
    }

    private func openTable(on session: Session) async -> TableTabState {
        let state = TableTabState(object: SchemaObject(kind: .table, name: "t"))
        state.load(session: session, catalog: SchemaCatalog(session: session))
        await state.buffer.waitUntilFinished()
        while !state.detailLoaded { await Task.yield() }
        return state
    }

    private func stored(in session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in session.connection.execute("SELECT id, name FROM t ORDER BY id") {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func newRows(_ rows: [[String]]) -> [[NewCell]] { rows.map { $0.map { .value(.text($0)) } } }

    private func texts(_ rows: [[String]]) -> [[BerryValue]] { rows.map { $0.map(BerryValue.text) } }

    @Test func tableTabShowsWhatWasSavedAndKeepsTheRest() async throws {
        try await withTable { session in
            let state = await openTable(on: session)
            state.stageEdit(row: 0, column: 1, text: "new")
            state.stageDeleteRows([1])
            state.stageEdit(row: 2, column: 1, text: "bad")
            state.stageEdit(row: 3, column: 1, text: "later")
            state.pasteRows("e\tadded")
            #expect(state.pendingCount == 5)

            await state.save(on: session)

            #expect(!state.isApplying)
            #expect(state.applyProgress == nil)
            #expect(state.buffer.rows == texts([["a", "new"], ["c", "old"], ["d", "old"]]))
            #expect(state.pendingDisplay == [1: [1: .text("bad")], 2: [1: .text("later")]])
            #expect(state.deletedRowIndexes.isEmpty)
            #expect(state.insertedRows == newRows([["e", "added"]]))
            #expect(state.pendingCount == 3)
            let message = try #require(state.applyError)
            #expect(message.contains("2 of 5") || message.contains("2 trên 5"))
            #expect(message.contains("CHECK"))
            #expect(message.contains("'later'"))

            // The rest applies once the refused edit is corrected, and what
            // was saved before is not sent again.
            state.stageEdit(row: 1, column: 1, text: "fixed")
            await state.save(on: session)
            #expect(state.applyError == nil)
            #expect(state.pendingCount == 0)
            let rows = try await stored(in: session)
            #expect(rows == texts([["a", "new"], ["c", "fixed"], ["d", "later"], ["e", "added"]]))
        }
    }

    /// What was saved cannot be undone. The steps after it still can, each on
    /// the row it was made on, which has moved up.
    @Test func onlyWhatWasNotSavedCanBeUndone() async throws {
        try await withTable { session in
            let state = await openTable(on: session)
            state.stageEdit(row: 0, column: 1, text: "draft")
            state.stageEdit(row: 2, column: 1, text: "draft")
            state.stageEdit(row: 0, column: 1, text: "new")
            state.stageDeleteRows([1])
            state.pasteRows("e\tadded")
            state.stageEdit(row: 2, column: 1, text: "bad")
            state.stageDeleteRows([3])
            state.staging.undo()

            await state.save(on: session)

            #expect(state.buffer.rows == texts([["a", "new"], ["c", "old"], ["d", "old"]]))
            #expect(state.pendingDisplay == [1: [1: .text("bad")]])
            #expect(state.staging.undoName == L("Edit Cell"))
            #expect(state.staging.redoName == L("Delete Row"))
            state.staging.redo()
            #expect(state.deletedRowIndexes == [2])
            state.staging.undo()
            state.staging.undo()
            #expect(state.pendingDisplay == [1: [1: .text("draft")]])
            #expect(state.insertedRows == newRows([["e", "added"]]))
            #expect(state.staging.undoName == L("Paste Row"))
            state.staging.undo()
            #expect(state.insertedRows.isEmpty)
            state.staging.undo()
            #expect(state.pendingCount == 0)
            #expect(state.staging.undoName == nil)
            for _ in 0..<3 { state.staging.redo() }
            await state.save(on: session)
            let rows = try await stored(in: session)
            #expect(rows == texts([["a", "new"], ["c", "old"], ["d", "old"]]))
            #expect(state.applyError?.contains("CHECK") == true)
        }
    }

    /// A blank new row sends no statement, so it is neither saved nor counted.
    @Test func newRowsThatWereSavedLeaveTheStagedOnes() async throws {
        try await withTable { session in
            let state = await openTable(on: session)
            state.addInsertRow()
            state.pasteRows("e\tfirst\na\trepeated\nf\tlast")

            await state.save(on: session)

            #expect(state.buffer.rowCount == 5)
            #expect(state.insertedRows == [[.unset, .unset]] + newRows([["a", "repeated"], ["f", "last"]]))
            #expect(state.pendingCount == 2)
            let rows = try await stored(in: session)
            #expect(rows.count == 5)
        }
    }

    /// Another client changed a row and deleted another in the meantime. Only
    /// what was saved is brought up to date, so the edit of the row that is
    /// gone stays where it was typed and in the statements of the next save.
    @Test func rowsThatWereNotSavedStayAsTheyAre() async throws {
        try await withTable { session in
            let state = await openTable(on: session)
            state.stageEdit(row: 0, column: 1, text: "new")
            state.stageEdit(row: 1, column: 1, text: "bad")
            state.stageEdit(row: 3, column: 1, text: "later")
            for try await _ in session.connection.execute("DELETE FROM t WHERE id = 'd'") {}
            for try await _ in session.connection.execute("UPDATE t SET name = 'other' WHERE id = 'c'") {}
            // Typed into the filter field and never submitted.
            state.filterClause = "id = 'a'"

            await state.save(on: session)

            #expect(state.buffer.rows == texts([["a", "new"], ["b", "old"], ["c", "old"], ["d", "old"]]))
            #expect(state.pendingDisplay == [1: [1: .text("bad")], 3: [1: .text("later")]])
            #expect(state.pendingCount == 2)
            #expect(state.previewStatements(session: session).last == #"UPDATE "t" SET "name" = 'later' WHERE "id" = 'd'"#)
        }
    }

    @Test func editorResultShowsWhatWasSavedAndKeepsTheRest() async throws {
        try await withTable { session in
            let sql = #"SELECT * FROM "t""#
            let buffer = ResultBuffer()
            buffer.consume(QueryService.execute(sql, on: session))
            let editing = ResultEditState()
            await editing.resolve(
                sql: sql, buffer: buffer, objects: [SchemaObject(kind: .table, name: "t")],
                catalog: SchemaCatalog(session: session)
            )
            #expect(editing.canEdit)
            editing.stageDeleteRows([0])
            editing.stageEdit(row: 1, column: 1, text: "bad")
            editing.stageDeleteRows([3])
            editing.pasteRows("e\tadded")

            await editing.save(on: session)

            #expect(editing.staging.review == nil)
            #expect(!editing.isApplying)
            #expect(buffer.rows == texts([["b", "old"], ["c", "old"], ["d", "old"]]))
            #expect(editing.pendingDisplay == [0: [1: .text("bad")]])
            #expect(editing.deletedRowIndexes == [2])
            #expect(editing.insertedRows == newRows([["e", "added"]]))
            #expect(editing.pendingCount == 3)
            #expect(editing.applyError?.contains("CHECK") == true)
        }
    }

    /// Discarding the rest must not show the old value of an edit that was
    /// saved, as if it had been undone.
    @Test func discardingTheRestKeepsWhatWasSaved() async throws {
        try await withTable { session in
            let state = await openTable(on: session)
            state.stageEdit(row: 0, column: 1, text: "new")
            state.stageEdit(row: 1, column: 1, text: "bad")
            await state.save(on: session)
            #expect(state.pendingCount == 1)

            state.discard()

            #expect(state.pendingCount == 0)
            #expect(state.applyError == nil)
            #expect(state.buffer.rows.prefix(2) == texts([["a", "new"], ["b", "old"]])[...])
        }
    }

    // MARK: While the edits are saved

    /// The second statement is held, so the first one is saved and the rest
    /// is not. An edit typed now would be dropped with those that were saved.
    @Test func progressCountsSavedEditsAndNoneIsStagedMeanwhile() async throws {
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let (reached, reach) = AsyncStream.makeStream(of: Void.self)
        let detail = TableDetail(
            ref: TableRef(name: "t"),
            columns: [
                ColumnInfo(name: "id", declaredType: "S", isNullable: false, defaultValue: nil, isPrimaryKey: true),
                ColumnInfo(name: "name", declaredType: "S", isNullable: true, defaultValue: nil, isPrimaryKey: false),
            ],
            indexes: [], foreignKeys: []
        )
        let connection = PagedConnection(
            columns: ["id", "name"], rows: texts([["a", "old"], ["b", "old"]]), detail: detail,
            hold: { call in
                guard case .execute(let sql) = call, sql.contains("'second'") else { return }
                reach.yield()
                for await _ in released { break }
            }
        )
        let session = Self.session(on: connection)
        let state = await openTable(on: session)
        state.stageEdit(row: 0, column: 1, text: "first")
        state.stageEdit(row: 1, column: 1, text: "second")

        let apply = Task { await state.save(on: session) }
        for await _ in reached { break }

        #expect(state.applyProgress == ApplyProgress(saved: 1, total: 2))
        state.stageEdit(row: 0, column: 1, text: "typed meanwhile")
        state.stageNull(row: 0, column: 1)
        state.stageDeleteRows([1])
        state.addInsertRow()
        state.pasteRows("c\tpasted")
        // Reloading would drop the edit that is not saved yet.
        state.reload(session: session)
        #expect(state.buffer.state == .complete)
        #expect(state.pendingCount == 2)
        #expect(state.insertedRows.isEmpty)
        #expect(state.pendingDisplay == [0: [1: .text("first")], 1: [1: .text("second")]])

        release.yield()
        await apply.value
        #expect(state.applyProgress == nil)
        #expect(state.pendingCount == 0)
    }

    // MARK: Status bar

    @Test(arguments: ["en", "vi"])
    func theStatusBarSaysThatEditsAreSavedOneByOne(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        #expect(BufferStatusBar.oneByOneNote(pendingCount: 1, savesOneByOne: true, bundle: bundle) == nil)
        #expect(BufferStatusBar.oneByOneNote(pendingCount: 5, savesOneByOne: false, bundle: bundle) == nil)
        let note = try #require(BufferStatusBar.oneByOneNote(pendingCount: 5, savesOneByOne: true, bundle: bundle))
        #expect(note.label == (language == "vi" ? "Lưu từng thay đổi" : "Saved one by one"))
        #expect(note.explanation.contains("transaction"))
        #expect(note.explanation.contains(language == "vi" ? "không hoàn tác được" : "cannot be rolled back"))

        let progress = ApplyProgress(saved: 3, total: 10)
        #expect(BufferStatusBar.pendingText(count: 10, progress: progress, bundle: bundle)
            == (language == "vi" ? "Đã lưu 3 trên 10" : "3 of 10 saved"))
        #expect(BufferStatusBar.pendingText(count: 10, progress: nil, bundle: bundle).contains("10"))
    }
}
