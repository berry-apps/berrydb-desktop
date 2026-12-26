import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// What a save reads before its first statement, so that it can be undone.
@Suite("Reads of a save")
struct SaveRecorderTests {
    private static let table = TableRef(name: "t")

    private func readsBefore(
        _ changes: ChangeSet, on driver: DriverID, _ dialect: any SQLDialect, columns: [String]? = nil
    ) async -> [String] {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(dialect.transactions)])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        // No row is there, so the save fails after its first statement.
        _ = try? await changes.apply(on: session, recorder: SaveRecorder(facts: UndoFacts(table: Self.table, columns: columns)))
        let first = connection.statements.firstIndex { $0.hasPrefix("UPDATE") || $0.hasPrefix("DELETE") }
        return connection.statements.prefix(first ?? 0).filter { $0.hasPrefix("SELECT") && $0.contains(" WHERE ") }
    }

    /// The lock of the statement that follows and no stronger one, and of an
    /// edited row only the columns that are needed.
    @Test func anEditLocksNoMoreThanItsUpdate() async {
        var edit = ChangeSet(table: Self.table, pkColumns: ["id"])
        edit.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("new"), original: .text("old"))
        #expect(await readsBefore(edit, on: .postgres, PostgresDriver.dialect)
            == [#"SELECT "id", "name" FROM "t" WHERE "id" = 1 FOR NO KEY UPDATE"#])
        #expect(await readsBefore(edit, on: .mysql, MySQLDriver.dialect) == ["SELECT `id`, `name` FROM `t` WHERE `id` = 1 FOR UPDATE"])
        #expect(await readsBefore(edit, on: .sqlserver, SQLServerDriver.dialect)
            == ["SELECT [id], [name] FROM [t] WITH (UPDLOCK) WHERE [id] = 1"])
    }

    @Test func aNewKeyAndADeleteLockTheKey() async {
        var move = ChangeSet(table: Self.table, pkColumns: ["id"])
        move.stageUpdate(pk: ["id": .int(1)], column: "id", value: .int(2), original: .int(1))
        #expect(await readsBefore(move, on: .postgres, PostgresDriver.dialect) == [#"SELECT "id" FROM "t" WHERE "id" = 1 FOR UPDATE"#])
        var delete = ChangeSet(table: Self.table, pkColumns: ["id"])
        delete.stageDelete(pk: ["id": .int(1)])
        // `SELECT *` leaves out an invisible column.
        #expect(await readsBefore(delete, on: .mysql, MySQLDriver.dialect, columns: ["id", "secret"])
            == ["SELECT `id`, `secret` FROM `t` WHERE `id` = 1 FOR UPDATE"])
    }

    /// The server masks one, and does not say the type of the other's value.
    @Test func aValueThatIsNotReadAsItIsIsNotOffered() async throws {
        var limits = RowLimits()
        limits.maskedColumns = ["mail"]
        for (column, type) in [("mail", "nvarchar"), ("any", "sql_variant"), ("name", "nvarchar")] {
            var edit = ChangeSet(table: Self.table, pkColumns: ["id"], catalogTypes: ["id": "int", column: type])
            edit.stageUpdate(pk: ["id": .int(1)], column: column, value: .text("new"), original: .text("old"))
            let connection = RecordedConnection(matching: .contains, replies: [
                .rows("SELECT", columns: ["id", column], rows: [[.int(1), .text("new")]]),
            ])
            let session = Session(
                id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "recorded"),
                connection: connection, capabilities: Capabilities(transactions: true), dialect: SQLiteDialect(),
                driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
            )
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            let recorder = SaveRecorder(facts: UndoFacts(table: Self.table, limits: limits))
            _ = try await edit.apply(on: session, recorder: recorder)
            let expected: LastSave.Obstacle? = column == "name" ? nil : .unwritable([column])
            #expect(await recorder.lastSave(first: 1)?.rows.map(\.obstacle) == [expected])
        }
    }

    /// Without the facts nobody knows what else the save changed.
    @Test func withoutFactsNoRowIsOffered() async throws {
        var edit = ChangeSet(table: Self.table, pkColumns: ["id"])
        edit.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("new"), original: .text("old"))
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("SELECT", columns: ["id", "name"], rows: [[.int(1), .text("new")]]),
        ])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: SQLiteDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let recorder = SaveRecorder(facts: nil)
        _ = try await edit.apply(on: session, recorder: recorder)
        #expect(await recorder.lastSave(first: 1)?.rows.map(\.obstacle) == [.effectsUnknown])
        #expect(await recorder.savedRows == nil)
    }

    @Test(arguments: [
        (BerryValue.double(.nan), BerryValue.double(.nan), true), (.double(0), .double(-0.0), false), (.double(1), .int(1), false),
        (.text("\u{E9}"), .text("e\u{301}"), false), (.json("{}"), .json("{}"), true), (.null, .null, true),
    ])
    func valuesAreComparedAsTheyAreStored(one: BerryValue, other: BerryValue, isSame: Bool) {
        #expect(one.isIdentical(to: other) == isSame)
        #expect(!one.isIdentical(to: nil))
    }
}
