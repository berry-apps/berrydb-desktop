import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// What an editor result shows after its edits were saved.
@MainActor
@Suite("ResultEditState")
struct ResultEditStateTests {
    /// The trigger writes `note` whenever a name is saved, so a row that was
    /// read again differs from the values that were sent.
    private static let setup = [
        "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, note TEXT DEFAULT 'new')",
        "INSERT INTO t (id, name) VALUES (1, 'one'), (2, 'two'), (3, 'three')",
        "CREATE TRIGGER noted AFTER UPDATE OF name ON t BEGIN UPDATE t SET note = 'changed' WHERE id = NEW.id; END",
    ]

    @Test func postApplyRefreshReadsTouchedRowsOnly() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let (editing, buffer) = await fixture.openResult("SELECT * FROM t")
            editing.stageEdit(row: 0, column: 1, text: "first")
            editing.stageDeleteRows([1])
            editing.pasteRows("4\tfour")
            try await fixture.behindTheGrid("UPDATE t SET name = 'elsewhere' WHERE id = 3")

            await editing.save(on: fixture.session)

            #expect(buffer.rows == [
                [.int(1), .text("first"), .text("changed")],
                [.int(3), .text("three"), .text("new")],
                [.int(4), .text("four"), .text("new")],
            ])
            #expect(editing.pendingCount == 0)
            #expect(editing.staging.savedRowsNote == nil)
            #expect(editing.applyError == nil)
        }
    }

    /// With a key made by the server all rows are read again, and with a
    /// typed one only the touched rows are.
    @Test(arguments: [true, false])
    func postApplyRefreshIsNotRecordedInHistory(serverMakesTheKey: Bool) async throws {
        try await SQLiteGridFixture.with(Self.setup, recordHistory: true) { fixture in
            let recorded = try await HistoryRecorder.statements(of: fixture.session, control: "SELECT 'control'") {
                let (editing, buffer) = await fixture.openResult("SELECT * FROM t")
                // Another text at each attempt, or the second one edits nothing.
                editing.stageEdit(row: 0, column: 1, text: UUID().uuidString)
                let key = serverMakesTheKey ? "" : String(Int.random(in: 100...1_000_000_000))
                editing.pasteRows("\(key)\tadded")
                await editing.save(on: fixture.session)
                #expect(buffer.rows.first?[2] == .text("changed"))
                #expect(editing.staging.savedRowsNote == nil)
            }
            #expect(recorded.contains { $0.hasPrefix("UPDATE") })
            #expect(recorded.contains { $0.hasPrefix("INSERT") })
            #expect(!recorded.contains { $0.contains("FROM") && $0.hasPrefix("SELECT") })
        }
    }

    /// The server gave the new row its key, so the row is found only by
    /// reading all of them.
    @Test func aNewRowWithAGeneratedKeyIsReadFromTheServer() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let (editing, buffer) = await fixture.openResult("SELECT * FROM t ORDER BY id")
            editing.pasteRows("\tadded")
            await editing.save(on: fixture.session)
            #expect(buffer.rows.last == [.int(4), .text("added"), .text("new")])
            #expect(editing.staging.savedRowsNote == nil)
            editing.stageEdit(row: 3, column: 1, text: "edited")
            #expect(editing.pendingCount == 1)
        }
    }

    /// A place without a value reads as NULL on SQLite, which finds no row.
    @Test func theRowsAreReadAgainWithTheValuesOfTheRun() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let one = TypedParameter(name: ":id", type: .integer, value: .int(1))
            let result = await fixture.openEditorResult("SELECT * FROM t WHERE id > :id ORDER BY id", parameters: [one])
            #expect(result.buffer.rows.count == 2)
            result.editing.pasteRows("\tadded")
            await result.editing.save(on: fixture.session)
            #expect(result.buffer.rows.map(\.first) == [.int(2), .int(3), .int(4)])
            #expect(result.buffer.rows.last == [.int(4), .text("added"), .text("new")])
            #expect(result.buffer.appendError == nil)
        }
    }

    @Test func rowsWithoutAKeyShowWhatWasSentAndSaySo() async throws {
        try await SQLiteGridFixture.with(["CREATE TABLE t (a TEXT, b TEXT DEFAULT 'x')", "INSERT INTO t VALUES ('1', '2')"]) {
            let (editing, buffer) = await $0.openResult("SELECT * FROM t")
            editing.pasteRows("3")
            await editing.save(on: $0.session)
            #expect(buffer.rows == [[.text("1"), .text("2")], [.text("3"), .null]])
            #expect(editing.staging.savedRowsNote != nil)
            #expect(editing.pendingCount == 0)
        }
    }

    @Test func aChangedKeyIsReadUnderItsNewValue() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let (editing, buffer) = await fixture.openResult("SELECT * FROM t")
            editing.stageEdit(row: 0, column: 0, text: "10")
            await editing.save(on: fixture.session)
            #expect(buffer.rows.first == [.int(10), .text("one"), .text("new")])
            #expect(editing.staging.savedRowsNote == nil)
        }
    }

    /// The edit is saved and the read that follows fails. The row keeps the
    /// values that were sent, and the grid says so.
    @Test func aFailedReadShowsWhatWasSent() async throws {
        let detail = TableDetail(
            ref: TableRef(name: "t"),
            columns: [
                ColumnInfo(name: "id", declaredType: "", isNullable: false, defaultValue: nil, isPrimaryKey: true),
                ColumnInfo(name: "name", declaredType: "", isNullable: true, defaultValue: nil, isPrimaryKey: false),
            ],
            indexes: [], foreignKeys: []
        )
        let connection = RecordedConnection(
            matching: .contains,
            replies: [
                .noTransactionIsOpen(.sqlite), .fails(#"FROM "t" WHERE"#),
                .rows("SELECT * FROM t", columns: ["id", "name"], rows: [[.int(1), .text("one")]]),
            ],
            tableDetail: detail
        )
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "read"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: TestSQLDialect(),
            driverDisplayName: "Read", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let buffer = ResultBuffer()
        buffer.consume(QueryService.execute("SELECT * FROM t", on: session))
        let editing = ResultEditState()
        await editing.resolve(
            sql: "SELECT * FROM t", buffer: buffer, objects: [SchemaObject(kind: .table, name: "t")],
            catalog: SchemaCatalog(session: session)
        )
        editing.stageEdit(row: 0, column: 1, text: "sent")
        await editing.save(on: session)

        #expect(connection.statements.contains { $0.hasPrefix("SELECT") && $0.contains("WHERE") })
        #expect(buffer.rows == [[.int(1), .text("sent")]])
        #expect(editing.pendingCount == 0)
        #expect(editing.applyError == nil)
        #expect(editing.staging.savedRowsNote != nil)
    }

    /// A trigger deleted the row that was just changed.
    @Test func aRowThatIsGoneIsReported() async throws {
        let setup = Self.setup + ["CREATE TRIGGER gone AFTER UPDATE OF name ON t WHEN NEW.name = 'bye' BEGIN DELETE FROM t WHERE id = NEW.id; END"]
        try await SQLiteGridFixture.with(setup) { fixture in
            let (editing, buffer) = await fixture.openResult("SELECT * FROM t")
            editing.stageEdit(row: 0, column: 1, text: "bye")
            await editing.save(on: fixture.session)
            #expect(buffer.rowCount == 3)
            #expect(editing.staging.savedRowsNote != nil)
        }
    }
}
