import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverMySQL
import BerryDriverSQLite
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("ChangeSet")
struct ChangeSetTests {
    private let dialect = TestSQLDialect()
    private let table = TableRef(name: "users")

    @Test func generatesUpdateWithEscaping() {
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .int(42)], column: "name", value: .text("O'Brien; DROP TABLE x"))
        #expect(changeSet.statements(dialect: dialect) == [
            #"UPDATE "users" SET "name" = 'O''Brien; DROP TABLE x' WHERE "id" = 42"#
        ])
    }

    @Test func coalescesRepeatedCellEdits() {
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("a"))
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("b"))
        #expect(changeSet.count == 1)
        #expect(changeSet.statements(dialect: dialect)[0].contains("'b'"))
    }

    @Test func multiColumnPrimaryKey() {
        var changeSet = ChangeSet(table: table, pkColumns: ["a", "b"])
        changeSet.stageUpdate(
            pk: ["b": .text("x"), "a": .int(1)],
            column: "v", value: .null
        )
        #expect(changeSet.statements(dialect: dialect) == [
            #"UPDATE "users" SET "v" = NULL WHERE "a" = 1 AND "b" = 'x'"#
        ])
    }

    @Test func insertRendersSortedColumns() {
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageInsert(values: ["name": .text("mai"), "id": .int(7), "note": .null])
        #expect(changeSet.statements(dialect: dialect) == [
            #"INSERT INTO "users" ("id", "name", "note") VALUES (7, 'mai', NULL)"#
        ])
    }

    /// Applies `values` as a new row of a table whose column `c` has a
    /// default, and returns what the column then holds.
    private func storedDefault(afterInserting values: ChangeSet.RowKey) async throws -> [BerryValue] {
        let connection = try SQLiteConnection(path: ":memory:")
        for try await _ in connection.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, c TEXT DEFAULT 'x')") {}
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "default"),
            connection: connection, capabilities: SQLiteDriver.capabilities, dialect: SQLiteDriver.dialect,
            driverDisplayName: SQLiteDriver.displayName, tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        var changeSet = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        changeSet.stageInsert(values: values)
        try await changeSet.apply(on: session)
        var stored: [BerryValue] = []
        for try await event in connection.execute("SELECT c FROM t") {
            if case .rows(let rows) = event { stored += rows.map { $0[0] } }
        }
        await connection.close()
        return stored
    }

    @Test func explicitNullOverridesDefault() async throws {
        #expect(try await storedDefault(afterInserting: ["id": .int(1), "c": .null]) == [.null])
    }

    @Test func untouchedCellOmittedFromInsert() async throws {
        #expect(try await storedDefault(afterInserting: ["id": .int(1)]) == [.text("x")])
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageInsert(values: ["id": .int(1)])
        #expect(changeSet.statements(dialect: dialect) == [#"INSERT INTO "users" ("id") VALUES (1)"#])
    }

    /// DynamoDB takes no `INSERT … (…) VALUES (…)`. The change set writes the
    /// form it takes, so the statement under review is the one that is sent.
    @Test func insertUsesTheDialectsOwnForm() {
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageInsert(values: ["name": .null, "id": .text("a")])
        let statements = changeSet.statements(dialect: DynamoDBDriver.dialect)
        #expect(statements == [#"INSERT INTO "users" VALUE {'id': 'a', 'name': NULL}"#])
        #expect(DangerGuard.classify(statements[0], driver: .dynamodb).map(\.effect)
            == DangerGuard.classify("INSERT INTO users (id) VALUES ('a')", driver: .dynamodb).map(\.effect))
    }

    @Test func deleteDropsPendingUpdatesForRow() {
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .int(5)], column: "name", value: .text("x"))
        changeSet.stageDelete(pk: ["id": .int(5)])
        changeSet.stageDelete(pk: ["id": .int(5)])   // idempotent
        #expect(changeSet.statements(dialect: dialect) == [
            #"DELETE FROM "users" WHERE "id" = 5"#
        ])
    }

    /// Written unquoted, `1--` would turn `WHERE "id" = 5` into a comment and
    /// the UPDATE into a write to every row.
    @Test func decimalValueCannotCommentOutWhere() {
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .int(5)], column: "price", value: .decimal("1--"))
        #expect(changeSet.statements(dialect: dialect) == [
            #"UPDATE "users" SET "price" = '1--' WHERE "id" = 5"#
        ])
    }

    @Test func tableWithoutPKIsReadOnly() {
        let changeSet = ChangeSet(table: table, pkColumns: [])
        #expect(!changeSet.canEdit)
    }

    @Test func nullSafeWhereClause() {
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageDelete(pk: ["id": .null])
        #expect(changeSet.statements(dialect: dialect) == [
            #"DELETE FROM "users" WHERE "id" IS NULL"#
        ])
    }

    /// The key's literal follows the type the catalog names, not the one a
    /// query result reports: SQL Server's driver reports `nvarchar` and
    /// `varchar` alike. A key whose type nobody read takes the form that is
    /// right for every type. A written value never does: a collation there
    /// adds nothing, and `N'...'` keeps every character the column can hold.
    @Test func sqlServerUsesCatalogTypeNotResultSetType() {
        let types = ["name": "nvarchar", "code": "varchar"]
        var changeSet = ChangeSet(table: table, pkColumns: ["name", "code", "alias"], catalogTypes: types)
        let pk: ChangeSet.RowKey = ["name": .text("Ấn"), "code": .text("ß"), "alias": .text("é")]
        changeSet.stageUpdate(pk: pk, column: "code", value: .text("ß2"))
        changeSet.stageInsert(values: ["code": .text("ß3")])
        changeSet.stageDelete(pk: ["code": .text("ss"), "name": .null, "alias": .int(1)])
        let exact = "COLLATE Latin1_General_100_BIN2"
        #expect(changeSet.statements(dialect: SQLServerDriver.dialect) == [
            "UPDATE [users] SET [code] = N'ß2' WHERE [alias] = N'é' \(exact) AND [code] = N'ß' \(exact) AND [name] = N'Ấn'",
            "INSERT INTO [users] ([code]) VALUES (N'ß3')",
            "DELETE FROM [users] WHERE [alias] = 1 AND [code] = 'ss' AND [name] IS NULL",
        ])
    }

    @Test func columnsOfTheCatalogGiveTheKeyAndTheTypes() {
        let changeSet = ChangeSet(table: table, columns: [
            ColumnInfo(name: "id", declaredType: "varchar", isNullable: false, defaultValue: nil, isPrimaryKey: true),
            ColumnInfo(name: "note", declaredType: "nvarchar", isNullable: true, defaultValue: nil, isPrimaryKey: false),
        ])
        #expect(changeSet.pkColumns == ["id"])
        #expect(changeSet.catalogTypes == ["id": "varchar", "note": "nvarchar"])
    }

    // MARK: - Integration: apply against a real SQLite database

    @Test func appliesTransactionallyToSQLite() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-changeset-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }

        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path))

        func exec(_ sql: String) async throws -> [[BerryValue]] {
            var rows: [[BerryValue]] = []
            for try await event in QueryService.execute(sql, on: session, autoLimit: nil) {
                if case .rows(let batch) = event { rows += batch }
            }
            return rows
        }

        _ = try await exec("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, score REAL)")
        _ = try await exec("INSERT INTO t VALUES (1, 'an', 1.5), (2, 'binh', 2.5)")

        var changeSet = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("an-mới"))
        changeSet.stageInsert(values: ["id": .int(3), "name": .text("chi"), "score": .double(3.5)])
        changeSet.stageDelete(pk: ["id": .int(2)])
        let executed = try await changeSet.apply(on: session)
        #expect(executed.statements == 3)

        let rows = try await exec("SELECT id, name FROM t ORDER BY id")
        #expect(rows == [
            [.int(1), .text("an-mới")],
            [.int(3), .text("chi")],
        ])

        // Failure rolls back: second statement hits a UNIQUE violation.
        var failing = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        failing.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("không-được-ghi"))
        failing.stageInsert(values: ["id": .int(1), "name": .text("trùng-pk")])
        await #expect(throws: DriverError.self) {
            try await failing.apply(on: session)
        }
        let after = try await exec("SELECT name FROM t WHERE id = 1")
        #expect(after == [[.text("an-mới")]], "rollback must undo the first statement")

        await manager.close(session.id)
    }

    /// Without transactions the edits before a refused one stay, and the
    /// error says so instead of reading as if nothing was saved.
    @Test func applyWithoutTransactionsReportsTheEditsThatStay() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("INSERT")])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .dynamodb, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true),
            dialect: TestSQLDialect(transactions: .none), driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("a"))
        changeSet.stageInsert(values: ["id": .int(2)])

        let error = try await #require(throws: PartialApplyError.self) {
            try await changeSet.apply(on: session)
        }

        #expect(error.applied == [#"UPDATE "users" SET "name" = 'a' WHERE "id" = 1"#])
        #expect(error.total == 2)
        #expect(connection.statements == changeSet.statements(dialect: session.dialect))
    }

    /// Three edits on DynamoDB, the second refused: nothing is sent to open
    /// or undo a transaction, and the error accounts for every edit.
    @Test func dynamoDBApplyReportsNonAtomic() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("'b'")])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .dynamodb, name: "recorded"),
            connection: connection, capabilities: DynamoDBDriver.capabilities, dialect: DynamoDBDriver.dialect,
            driverDisplayName: DynamoDBDriver.displayName, tunnel: nil, recordHistory: false
        )
        #expect(!session.supportsTransactions)
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        for (id, name) in [(1, "a"), (2, "b"), (3, "c")] {
            changeSet.stageUpdate(pk: ["id": .int(Int64(id))], column: "name", value: .text(name))
        }
        let statements = changeSet.statements(dialect: session.dialect)
        let saved = SavedCounts()

        let error = try await #require(throws: PartialApplyError.self) {
            try await changeSet.apply(on: session, onSaved: { await saved.add($0) })
        }

        #expect(connection.statements == Array(statements.prefix(2)))
        #expect(error.applied == [statements[0]])
        #expect(error.failedStatement == statements[1])
        #expect(error.notRun == [statements[2]])
        #expect(!error.failedMayBeApplied)
        #expect(await saved.counts == [1])

        let outcome = try await TransactionScope.run(on: session) { runner in
            try await runner.run(statements[0])
            return ((), .commit)
        }
        #expect(!outcome.isAtomic)
    }

    /// Without an answer the server may have carried out the statement, and
    /// DynamoDB says the same of a write it answers with HTTP 500.
    @Test(arguments: [
        (DriverError.connectionFailed("timed out"), true), (.connectionLost("reset"), true), (.cancelled, true),
        (.queryFailed(message: "InternalServerError: ", code: 500), true),
        (.notConnected, false), (.queryFailed(message: "refused", code: 400), false),
    ])
    func aLostAnswerLeavesTheFailedEditOpen(failure: DriverError, mayBeApplied: Bool) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("'b'", with: failure)])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .dynamodb, name: "recorded"),
            connection: connection, capabilities: DynamoDBDriver.capabilities, dialect: DynamoDBDriver.dialect,
            driverDisplayName: DynamoDBDriver.displayName, tunnel: nil, recordHistory: false
        )
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("a"))
        changeSet.stageUpdate(pk: ["id": .int(2)], column: "name", value: .text("b"))

        let error = try await #require(throws: PartialApplyError.self) { try await changeSet.apply(on: session) }

        #expect(error.failedMayBeApplied == mayBeApplied)
    }

    /// In a transaction nothing is saved before the COMMIT, so no count is
    /// reported on the way.
    @Test func applyInATransactionReportsNoSavedEdits() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: TestSQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageInsert(values: ["id": .int(1)])
        let saved = SavedCounts()

        #expect(try await changeSet.apply(on: session, onSaved: { await saved.add($0) }).statements == 1)

        #expect(await saved.counts.isEmpty)
    }

    @Test func removesTheFirstChangesOnly() {
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("a"))
        changeSet.stageDelete(pk: ["id": .int(2)])
        changeSet.removeFirst(1)
        #expect(changeSet.changes == [.delete(pk: ["id": .int(2)])])
        changeSet.removeFirst(5)
        #expect(changeSet.isEmpty)
    }

    /// The grid shows no SQL before Apply, so its statements go through the
    /// gate as one request instead of skipping the soft confirms. On
    /// production, with no prompter, the request is refused.
    @Test func applyUsesAuthorizationNotPreconfirmFlag() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-changeset-gate-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path, name: "Orders"), isProduction: true)
        for sql in ["CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES (1, 'a'), (2, 'b')"] {
            for try await _ in session.connection.execute(sql) {}
        }
        func count() async throws -> [[BerryValue]] {
            var rows: [[BerryValue]] = []
            for try await event in session.connection.execute("SELECT count(*) FROM t") {
                if case .rows(let batch) = event { rows += batch }
            }
            return rows
        }

        var changeSet = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        changeSet.stageDelete(pk: ["id": .int(2)])
        await #expect(throws: DriverError.self) {
            try await changeSet.apply(on: session)
        }
        #expect(try await count() == [[.int(2)]], "an unapproved delete must not run")

        let prompter = RecordingPrompter(.typeExpectedName)
        let authorization = try #require(await QueryService.authorize(
            changeSet.statements(dialect: session.dialect), on: session, presenter: prompter
        ))
        #expect(try await changeSet.apply(on: session, authorization: authorization).statements == 1)
        #expect(try await count() == [[.int(1)]])
        #expect(prompter.prompts.count == 1)
        await manager.close(session.id)
    }

    /// The grid holds the dialect as `any SQLDialect`; MySQL's literal for a
    /// value with a backslash must still be the one that statement gets.
    @Test func mysqlUpdateWithBackslashUsesDialectLiteral() {
        var changeSet = ChangeSet(table: table, pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .text(#"k\"#)], column: "path", value: .text(#"C:\new"#))
        #expect(changeSet.statements(dialect: MySQLDriver.dialect) == [
            "UPDATE `users` SET `path` = _utf8mb4 X'433a5c6e6577' WHERE `id` = _utf8mb4 X'6b5c'"
        ])
    }

    /// A PostgreSQL `date` key is matched with a date literal, and a
    /// `timestamptz` value carries its offset, so neither depends on the
    /// session's `TimeZone`.
    @Test func postgresDateUsesDateLiteral() {
        var changeSet = ChangeSet(table: table, pkColumns: ["day"])
        let instant = Date(timeIntervalSince1970: 1_700_000_000.123456)
        changeSet.stageUpdate(
            pk: ["day": .date(DateComponents(year: 2024, month: 2, day: 29))],
            column: "seen", value: .timestamp(instant, hasTimezone: true)
        )
        #expect(changeSet.statements(dialect: PostgresDriver.dialect) == [
            #"UPDATE "users" SET "seen" = '2023-11-14 22:13:20.123456+00:00' WHERE "day" = '2024-02-29'"#
        ])
    }
}

private actor SavedCounts {
    private(set) var counts: [Int] = []
    func add(_ count: Int) { counts.append(count) }
}
