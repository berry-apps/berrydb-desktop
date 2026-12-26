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

    private static func session(
        on connection: RecordedConnection, driver: DriverID = .sqlite, dialect: any SQLDialect = SQLiteDialect()
    ) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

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
            let session = Self.session(on: connection)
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
        let session = Self.session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let recorder = SaveRecorder(facts: nil)
        _ = try await edit.apply(on: session, recorder: recorder)
        #expect(await recorder.lastSave(first: 1)?.rows.map(\.obstacle) == [.effectsUnknown])
        #expect(await recorder.savedRows == nil)
    }

    /// A policy hides rows of the table that refers to this one, so none is
    /// found, and the server can delete some all the same. It does not when
    /// the key keeps the row from being deleted.
    @Test(arguments: [.cascade, .setNull, nil, .restrict, .noAction] as [ForeignKeyAction?])
    func hiddenRowsThatFollowAreNotRisked(action: ForeignKeyAction?) async throws {
        let child = TableRef(name: "child")
        let key = ForeignKeyConstraint(
            source: child, target: Self.table, ordinal: 0, pairs: [.init(column: "t_id", referencedColumn: "id")],
            onDelete: action, onUpdate: .noAction, isEnforced: true, isValidated: true
        )
        var limits = RowLimits()
        limits.filteredTables = [child]
        let facts = UndoFacts(table: Self.table, keys: [key], columns: ["id"], limits: limits)
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("FROM \"child\"", columns: ["t_id"], rows: []), .rows("SELECT", columns: ["id"], rows: [[.int(1)]]),
        ])
        let session = Self.session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let expected: LastSave.Obstacle? = action == .restrict || action == .noAction ? nil : .effectsUnknown

        var delete = ChangeSet(table: Self.table, pkColumns: ["id"])
        delete.stageDelete(pk: ["id": .int(1)])
        let recorder = SaveRecorder(facts: facts)
        _ = try await delete.apply(on: session, recorder: recorder)
        #expect(await recorder.lastSave(first: 1)?.rows.map(\.obstacle) == [expected])

        let cell = LastSave.Cell(column: "id", earlier: nil, saved: .int(1))
        let added = LastSave.Row(kind: .added, key: ["id": .int(1)], cells: [cell])
        let save = LastSave(table: ChangeSet(table: Self.table, pkColumns: ["id"]), facts: facts, rows: [added])
        let undo = try await save.undo(on: session, facts: facts)
        #expect(undo.leftOut.map(\.obstacle) == (expected == nil ? [] : [expected]))
        #expect(undo.changes.count == (expected == nil ? 1 : 0))
    }

    /// Its server checks the foreign keys all the same. The rows that need
    /// none of the tables are undone.
    @Test func aTableThatMayNotBeReadRefusesItsRowsOnly() async throws {
        func key(_ source: TableRef, _ target: TableRef, _ column: String, _ referenced: String) -> ForeignKeyConstraint {
            ForeignKeyConstraint(
                source: source, target: target, ordinal: 0, pairs: [.init(column: column, referencedColumn: referenced)],
                onDelete: .noAction, onUpdate: .noAction, isEnforced: true, isValidated: true
            )
        }
        let keys = [key(TableRef(name: "child"), Self.table, "t_id", "id"), key(Self.table, TableRef(name: "parent"), "p", "id")]
        let facts = UndoFacts(table: Self.table, keys: keys)
        func deleted(_ id: Int64, parent: BerryValue) -> LastSave.Row {
            let cells: [LastSave.Cell] = [
                .init(column: "id", earlier: .int(id), saved: nil), .init(column: "p", earlier: parent, saved: nil),
            ]
            return LastSave.Row(kind: .deleted, key: ["id": .int(id)], cells: cells)
        }
        let cell = LastSave.Cell(column: "id", earlier: nil, saved: .int(3))
        let added = LastSave.Row(kind: .added, key: ["id": .int(3)], cells: [cell])
        let rows = [deleted(1, parent: .int(7)), deleted(2, parent: .null), added]
        let save = LastSave(table: ChangeSet(table: Self.table, pkColumns: ["id"]), facts: facts, rows: rows)
        func review(readingFailsWith error: any Error) async throws -> SaveUndo {
            let session = Self.session(on: RecordedConnection(matching: .contains, replies: [
                .fails("FROM \"child\"", with: error), .fails("FROM \"parent\"", with: error),
                .rows("SELECT", columns: ["id"], rows: [[.int(3)]]),
            ]))
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            return try await save.undo(on: session, facts: facts)
        }
        let undo = try await review(readingFailsWith: DriverError.queryFailed(message: "permission denied", code: nil))
        #expect(undo.leftOut.map(\.obstacle) == [.relatedNotRead(["parent"]), .relatedNotRead(["child"])])
        #expect(undo.changes.count == 1)
        await #expect(throws: (any Error).self) { _ = try await review(readingFailsWith: DriverError.connectionLost("gone")) }
    }

    @Test func anUnknownActionCountsAsOneThatChangesRows() {
        func facts(_ action: ForeignKeyAction?) -> UndoFacts {
            UndoFacts(table: Self.table, keys: [ForeignKeyConstraint(
                source: TableRef(name: "child"), target: Self.table, ordinal: 0, pairs: [.init(column: "t_id", referencedColumn: "id")],
                onDelete: .noAction, onUpdate: action, isEnforced: true, isValidated: true
            )])
        }
        #expect(facts(nil).obstacle(toChanging: ["ID"], key: ["id"]) == .effectsUnknown)
        #expect(facts(nil).obstacle(toChanging: ["name"], key: ["id"]) == nil)
        #expect(facts(.setNull).obstacle(toChanging: ["id"], key: ["id"]) == .changedOtherTables(["child"]))
        #expect(facts(.cascade).obstacle(toChanging: ["id"], key: ["id"]) == nil)
    }

    /// The keys of the table itself name neither the rows nor the foreign keys
    /// of the tables below it.
    @Test func whatIsBelowTheTableCounts() {
        func facts(_ below: RowLimits.TablesBelow, deletes: Bool? = nil) -> UndoFacts {
            var limits = RowLimits()
            limits.tablesBelow = below
            if let deletes {
                let note = TableRef(database: "public", name: "note")
                limits.keysBelow = [RowLimits.KeyBelow(source: note, columns: ["code"], changesRowsOnDelete: deletes)]
            }
            return UndoFacts(table: Self.table, limits: limits)
        }
        #expect(facts(.none).obstacleToDeleting == nil)
        #expect(facts(.partitions).obstacleToDeleting == nil)
        #expect(facts(.inheriting).obstacleToDeleting == .isInherited)
        #expect(facts(.partitions, deletes: true).obstacleToDeleting == .isReferencedBelow(["note"]))
        #expect(facts(.partitions, deletes: false).obstacleToDeleting == nil)

        #expect(facts(.partitions, deletes: false).obstacle(toChanging: ["name"], key: ["id"]) == nil)
        #expect(facts(.partitions, deletes: false).obstacle(toChanging: ["CODE"], key: ["id"]) == .isReferencedBelow(["note"]))
        #expect(facts(.partitions).obstacle(toChanging: ["Id"], key: ["id"]) == .changesPartition)
        #expect(facts(.inheriting).obstacle(toChanging: ["id"], key: ["id"]) == nil)
    }

    /// A session of MySQL whose time zone is `zone`, over a table with the
    /// edited row 2 and without the deleted row 1.
    private static func mysql(in zone: String) -> Session {
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(MySQLDriver.dialect.transactions),
            // A moment as a literal names the time zone of the session, too.
            .rows("FROM_UNIXTIME", columns: ["repeated"], rows: [[.int(0)]]),
            .rows("time_zone", columns: ["zone"], rows: [[.text(zone)]]),
            .rows("SELECT", columns: ["id", "name"], rows: [[.int(2), .text("new")]]),
        ])
        return session(on: connection, driver: .mysql, dialect: MySQLDriver.dialect)
    }

    /// The server sends the time of the session's clock and reads it by the
    /// clock the session has then. A value without a time zone is told from a
    /// `datetime` by the type of its column.
    @Test(arguments: [false, true])
    func aTimestampIsPutBackOnlyInItsTimeZone(hasTimezone: Bool) async throws {
        let types = ["id": "int", "name": "text", "seen_at": hasTimezone ? "" : "timestamp(6)", "other": "timestamp"]
        var table = ChangeSet(table: Self.table, pkColumns: ["id"], catalogTypes: types)
        table.timestampZones = [""]
        let seen = BerryValue.timestamp(Date(timeIntervalSince1970: 1_710_072_000), hasTimezone: hasTimezone)
        let deletedCells: [LastSave.Cell] = [
            .init(column: "id", earlier: .int(1), saved: nil), .init(column: "seen_at", earlier: seen, saved: nil),
        ]
        let editedCells: [LastSave.Cell] = [.init(column: "name", earlier: .text("old"), saved: .text("new"))]
        let rows: [LastSave.Row] = [
            .init(kind: .deleted, key: ["id": .int(1)], cells: deletedCells),
            .init(kind: .changed, key: ["id": .int(2)], cells: editedCells),
        ]
        let facts = UndoFacts(table: Self.table)
        let save = LastSave(table: table, facts: facts, rows: rows, timeZone: "+00:00")
        let same = Self.mysql(in: "+00:00"), other = Self.mysql(in: "+07:00")
        defer { for session in [same, other] { SessionStateTracker.shared.forget(sessionID: session.id) } }

        let refused = try await save.undo(on: other, facts: facts)
        #expect(refused.leftOut.map(\.obstacle) == [.unwritable(["seen_at"])])
        #expect(refused.changes.count == 1)
        let undo = try await save.undo(on: same, facts: facts)
        #expect(undo.leftOut.isEmpty)
        #expect(undo.changes.count == 2)
        // The rows of the grid were read before the zone of the save was set.
        #expect(undo.changes.timestampZones.isEmpty)
        // The zone changed while the review was open.
        let error = await #expect(throws: RowConflictError.self) { _ = try await undo.apply(on: other, facts: facts) }
        #expect(error?.reason == .setupChanged)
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
