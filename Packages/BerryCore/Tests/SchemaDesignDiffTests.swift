import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

/// Changes of several tables as one, and new names for tables.
@Suite("Schema design diff")
struct SchemaDesignDiffTests {
    private static let engines: [DriverID] = [.postgres, .mysql, .sqlite, .sqlserver]

    private func table(_ name: String, keys: [(String, String)] = [], references column: String = "id") -> TableDesign {
        TableDesign(
            name: name, columns: [ColumnDesign(name: "id", type: "int", isNullable: false, isPrimaryKey: true)]
                + keys.map { ColumnDesign(name: $0.0, type: "int") },
            foreignKeys: keys.map { ForeignKeyDesign(column: $0.0, referencedTable: $0.1, referencedColumn: column) }
        )
    }

    /// What a plan does, without the definitions.
    private func steps(_ plan: SchemaChangePlan) -> [String] {
        plan.changes.map { change in
            switch change {
            case .createTable(let table, let spec):
                "create \(table.name)" + spec.foreignKeys.map { " -> \($0.referencedTable)" }.joined()
            case .renameTable(let table, let name): "rename \(table.name) to \(name)"
            case .addColumn(let table, let column): "add \(table.name).\(column.name)"
            case .dropColumn(let table, let column): "drop \(table.name).\(column.name)"
            case .createIndex(let table, let index): "index \(table.name).\(index.name)"
            case .addForeignKey(let table, let key): "key \(table.name) -> \(key.referencedTable)"
            case .dropForeignKey(let table, let key): "drop key \(table.name) -> \(key.referencedTable)"
            default: "\(change)"
            }
        }
    }

    private func plan(_ original: [TableDesign], _ edited: [TableDesign], _ driver: DriverID = .postgres) -> SchemaChangePlan {
        DesignEditDiff.plan(original: SchemaDesign(tables: original), edited: SchemaDesign(tables: edited), driver: driver)
    }

    // MARK: New tables

    @Test func tablesAreCreatedAfterTheOnesTheyReference() {
        let tables = [table("a", keys: [("b_id", "b")]), table("b", keys: [("c_id", "c")]), table("c")]
        #expect(steps(plan([], tables)) == ["create c", "create b -> c", "create a -> b"])
    }

    @Test func aCircleOfNewTablesAddsOneKeyAfterwards() {
        let tables = [table("teams", keys: [("owner_id", "members")]), table("members", keys: [("team_id", "teams")])]
        #expect(steps(plan([], tables)) == ["create members", "create teams -> members", "key members -> teams"])
        // SQLite takes a key to a table that comes later, and adds none.
        #expect(steps(plan([], tables, .sqlite)) == ["create members -> teams", "create teams -> members"])
    }

    @Test func aTableThatReferencesItselfIsNotACircle() {
        #expect(steps(plan([], [table("nodes", keys: [("parent_id", "nodes")])])) == ["create nodes -> nodes"])
    }

    /// The key needs the unique index, which comes after the tables.
    @Test func aKeyToAnIndexedColumnWaitsForTheIndex() {
        var parent = table("p")
        parent.columns.append(ColumnDesign(name: "code", type: "int"))
        parent.indexes = [IndexDesign(name: "u", columns: ["code"], isUnique: true)]
        let child = table("c", keys: [("p_code", "p")], references: "code")
        #expect(steps(plan([], [child, parent])) == ["create p", "create c", "index p.u", "key c -> p"])
    }

    @Test func aKeyToAnExistingTableStaysInTheNewOne() {
        #expect(steps(plan([], [table("c", keys: [("p_id", "elsewhere")])])) == ["create c -> elsewhere"])
        // This one gets the column it refers to in the same change.
        let parent = table("p")
        var edited = parent
        edited.columns.append(ColumnDesign(name: "code", type: "int"))
        #expect(steps(plan([parent], [edited, table("c", keys: [("p_code", "p")], references: "code")]))
            == ["create c", "add p.code", "key c -> p"])
    }

    // MARK: New names

    @Test(arguments: engines)
    func aTableIsRenamedFirstAndThenChanged(driver: DriverID) throws {
        let original = table("usr", keys: [("boss_id", "usr")])
        var edited = original
        edited.name = "users"
        edited.columns.append(ColumnDesign(name: "note", type: "int"))
        edited.indexes = [IndexDesign(name: "i", columns: ["note"])]
        let planned = plan([original], [edited], driver)
        #expect(planned.blocked.isEmpty)
        #expect(steps(planned) == ["rename usr to users", "add users.note", "index users.i"])
        let dialect: any SQLDialect = switch driver {
        case .mysql: MySQLDialect()
        case .sqlserver: SQLServerDialect()
        case .sqlite: SQLiteDialect()
        default: PostgresDialect()
        }
        let sql = try #require(driver.schemaChangeEmitter).statements(for: planned, dialect: dialect)
        #expect(sql.contains { $0.risks.contains(.tableRenamed) })
        let first: [String] = switch driver {
        case .mysql:
            ["ALTER TABLE `usr`\n  RENAME TO `users`,\n  ADD COLUMN `note` int,\n  ADD INDEX `i` (`note`)"]
        case .sqlserver: ["EXEC sp_rename N'[usr]', N'users', N'OBJECT'"]
        case .sqlite: ["PRAGMA legacy_alter_table = OFF", #"ALTER TABLE "usr" RENAME TO "users""#]
        default: [#"ALTER TABLE "usr" RENAME TO "users""#]
        }
        #expect(Array(sql.map(\.sql).prefix(first.count)) == first)
    }

    @Test func aRenameOnLibSQLIsBlocked() {
        let original = table("a")
        var edited = original
        edited.name = "b"
        #expect(plan([original], [edited], .libsql).blocked.map(\.reason) == [.tableRenamed])
    }

    /// A key that was read still means the table it was read with, and a new
    /// one may use either name.
    @Test(arguments: ["usr", "users"])
    func keysFollowTheNewName(typed: String) {
        let parent = table("usr"), child = table("c", keys: [("usr_id", "usr")])
        var renamed = parent, edited = child
        renamed.name = "users"
        edited.columns.append(ColumnDesign(name: "other_id", type: "int"))
        edited.foreignKeys.append(ForeignKeyDesign(column: "other_id", referencedTable: typed, referencedColumn: "id"))
        #expect(steps(plan([parent, child], [renamed, edited])) == ["rename usr to users", "add c.other_id", "key c -> users"])
    }

    @Test func aNameIsTakenOnceItIsFree() {
        let first = table("a"), second = table("b")
        var edited = [first, second]
        (edited[0].name, edited[1].name) = ("b", "c")
        #expect(steps(plan([first, second], edited)) == ["rename b to c", "rename a to b"])
        #expect(steps(plan([first], [edited[0], table("a")])) == ["rename a to b", "create a"])
        (edited[0].name, edited[1].name) = ("b", "a")
        #expect(plan([first, second], edited).blocked.map(\.reason) == [.renameCycle(["a", "b"])])
    }

    /// The clauses of one table are not gathered across the steps: a key of
    /// `c` needs the index of `p`.
    @Test func mysqlAddsKeysAfterTheIndexesOfOtherTables() throws {
        var child = table("c", keys: [("p_code", "p")], references: "id")
        child.foreignKeys[0].constraintName = "fk"
        var parent = table("p")
        parent.columns.append(ColumnDesign(name: "code", type: "int"))
        var edited = [child, parent]
        edited[0].foreignKeys[0].referencedColumn = "code"
        edited[0].columns.append(ColumnDesign(name: "note", type: "int"))
        edited[1].indexes = [IndexDesign(name: "u", columns: ["code"], isUnique: true)]
        let planned = plan([child, parent], edited, .mysql)
        #expect(try MySQLSchemaChangeEmitter().statements(for: planned, dialect: MySQLDialect()).map(\.sql) == [
            "ALTER TABLE `c` DROP FOREIGN KEY `fk`", "ALTER TABLE `c` ADD COLUMN `note` int",
            "ALTER TABLE `p` ADD UNIQUE INDEX `u` (`code`)",
            "ALTER TABLE `c` ADD CONSTRAINT `fk` FOREIGN KEY (`p_code`) REFERENCES `p` (`code`)",
        ])
    }

    // MARK: New names of columns that other tables refer to

    /// What the keys to add refer to.
    private func addedKeys(_ plan: SchemaChangePlan) -> [String] {
        plan.changes.compactMap { change in
            guard case .addForeignKey(let table, let key) = change else { return nil }
            return "\(table.name) -> \(key.referencedTable)." + key.pairs.map(\.referencedColumn).joined(separator: ",")
        }
    }

    /// The old key goes before the column is renamed, and the new one is
    /// added to a table that knows the new name only.
    @Test(arguments: [DriverID.postgres, .mysql])
    func aChangedKeyTakesTheNewNameOfAColumnOfItsParent(driver: DriverID) throws {
        let parent = table("users")
        var child = table("orders", keys: [("user_id", "users")])
        child.foreignKeys[0].constraintName = "k"
        var renamed = parent, edited = child
        renamed.columns[0].name = "uid"
        edited.foreignKeys[0].onDelete = .cascade
        let planned = plan([parent, child], [renamed, edited], driver)
        #expect(planned.blocked.isEmpty)
        let emitter = try #require(driver.schemaChangeEmitter)
        let sql = try emitter.statements(for: planned, dialect: driver.testDialect).map(\.sql)
        let expected: [String] = driver == .mysql
            ? [
                "ALTER TABLE `orders` DROP FOREIGN KEY `k`", "ALTER TABLE `users` RENAME COLUMN `id` TO `uid`",
                "ALTER TABLE `orders` ADD CONSTRAINT `k` FOREIGN KEY (`user_id`) REFERENCES `users` (`uid`) ON DELETE CASCADE",
            ]
            : [
                #"ALTER TABLE "orders" DROP CONSTRAINT "k""#, #"ALTER TABLE "users" RENAME COLUMN "id" TO "uid""#,
                #"ALTER TABLE "orders" ADD CONSTRAINT "k" FOREIGN KEY ("user_id") REFERENCES "users" ("uid") ON DELETE CASCADE"#,
            ]
        #expect(sql == expected)
        // The server lets a key that is not edited follow.
        let untouched = plan([parent, child], [renamed, child], driver)
        #expect(untouched == SchemaChangePlan(changes: [.renameColumn(TableRef(name: "users"), from: "id", to: "uid")]))
    }

    /// The designer offers the names that are on the server, and the new one
    /// can be typed.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver], ["id", "uid"])
    func aNewKeyTakesTheNewNameOfAColumn(driver: DriverID, typed: String) {
        let parent = table("usr"), child = table("orders")
        var renamed = parent, edited = child
        renamed.name = "users"
        renamed.columns[0].name = "uid"
        edited.columns.append(ColumnDesign(name: "user_id", type: "int"))
        edited.foreignKeys = [ForeignKeyDesign(column: "user_id", referencedTable: "usr", referencedColumn: typed)]
        let new = table("invoices", keys: [("user_id", "usr")], references: typed)
        let planned = plan([parent, child], [renamed, edited, new], driver)
        #expect(planned.blocked.isEmpty)
        #expect(addedKeys(planned) == ["orders -> users.uid", "invoices -> users.uid"])
    }

    /// SQLite keeps the key in the CREATE TABLE, which runs after the rename.
    @Test func aNewTableOnSQLiteTakesTheNewNameOfAColumn() {
        let parent = table("users")
        var renamed = parent
        renamed.columns[0].name = "uid"
        let planned = plan([parent], [renamed, table("orders", keys: [("user_id", "users")])], .sqlite)
        let created = planned.changes.compactMap { change -> TableSpec? in
            if case .createTable(_, let spec) = change { spec } else { nil }
        }
        #expect(created.first?.foreignKeys.first?.pairs == [.init(column: "user_id", referencedColumn: "uid")])
    }

    /// A key that was read means the column it was read with, also when a new
    /// column takes the name. A name typed since means the new one.
    @Test func aNameThatIsTakenAgainIsTheColumnOfItsTime() {
        let parent = table("users")
        var child = table("orders", keys: [("user_id", "users"), ("payer_id", "users")])
        for place in child.foreignKeys.indices { child.foreignKeys[place].constraintName = "k\(place)" }
        var renamed = parent, edited = child
        renamed.columns[0].name = "uid"
        renamed.columns.append(ColumnDesign(name: "id", type: "int"))
        edited.foreignKeys[0].onDelete = .cascade
        edited.foreignKeys[1] = ForeignKeyDesign(column: "payer_id", referencedTable: "users", referencedColumn: "id")
        #expect(addedKeys(plan([parent, child], [renamed, edited])) == ["orders -> users.uid", "orders -> users.id"])
    }

    /// No statement is sent for a key whose column another table loses.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver])
    func aRemovedColumnOfTheParentBlocksItsKeys(driver: DriverID) throws {
        let parent = table("users")
        var child = table("orders", keys: [("user_id", "users")])
        child.foreignKeys[0].constraintName = "k"
        var less = parent
        less.columns = [ColumnDesign(name: "name", type: "int")]
        var edited = child
        edited.foreignKeys[0].onDelete = .cascade
        for tables in [[less, child], [less, edited]] {
            #expect(plan([parent, child], tables, driver).blocked.map(\.reason) == [.usesRemovedColumn("id")])
        }
        let new = table("invoices", keys: [("user_id", "users")])
        let blocked = try #require(plan([parent], [less, new], driver).blocked.first)
        #expect(blocked.reason == .usesRemovedColumn("id") && blocked.name == "user_id")

        // `id` of the child is another column and stays.
        let change = try #require(plan([parent, child], [less, edited], driver).blocked.first)
        #expect(change.reverted(in: edited, original: child) == child)
        #expect(blocked.reverted(in: new, original: TableDesign()).foreignKeys.isEmpty)
        // With its key gone too, the column can go.
        edited.foreignKeys = []
        edited.columns.removeLast()
        #expect(plan([parent, child], [less, edited], driver).blocked.isEmpty)
    }

    @Test func aDroppedKeyFollowsARenamedTable() {
        let table = TableRef(name: "c")
        let key = SchemaChange.addForeignKey(table, ForeignKeySpec(
            constraintName: "k", column: "a", referencedTable: "p", referencedColumn: "id"
        ))
        let after = key.renamed(by: [.renameTable(TableRef(name: "p"), to: "q")]).renamed(by: [.renameTable(table, to: "d")])
        #expect(after == .addForeignKey(TableRef(name: "d"), ForeignKeySpec(
            constraintName: "k", column: "a", referencedTable: "q", referencedColumn: "id"
        )))
        // MySQL does both in one statement.
        let parent = key.renamed(by: [
            .renameTable(TableRef(name: "p"), to: "q"), .renameColumn(TableRef(name: "q"), from: "id", to: "uid"),
        ])
        #expect(parent == .addForeignKey(table, ForeignKeySpec(
            constraintName: "k", column: "a", referencedTable: "q", referencedColumn: "uid"
        )))
    }

    /// Another table gets the old name in the same run, and its columns are
    /// not those of the first.
    @Test func aColumnIsFollowedThroughTheNewNameOfItsTable() {
        let old = TableRef(database: "s", name: "orders"), new = TableRef(database: "s", name: "bills")
        let changes: [SchemaChange] = [
            .renameTable(old, to: "bills"), .renameTable(TableRef(database: "s", name: "orders_new"), to: "orders"),
            .renameColumn(old, from: "note", to: "other"), .renameColumn(new, from: "note", to: "remark"),
            .dropColumn(new, ColumnSpec(name: "total", type: "integer")),
        ]
        #expect(SchemaChange.name(of: "note", in: old, after: changes) == "remark")
        #expect(SchemaChange.name(of: "total", in: old, after: changes) == nil)
        #expect(SchemaChange.name(of: "id", in: old, after: changes) == "id")
        let swap: [SchemaChange] = [.renameColumn(old, from: "a", to: "b"), .renameColumn(old, from: "b", to: "a")]
        #expect(["a", "b"].map { SchemaChange.name(of: $0, in: old, after: swap) } == ["b", "a"])
    }
}

/// On a file, so no server is needed.
@Suite("Schema design on SQLite")
struct SchemaDesignSQLiteTests {
    private func withTables(_ body: (AlterationFixture, TableDesign) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-rename-\(UUID().uuidString).sqlite")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        try await AlterationFixture.run(.sqlite(path: url.path), setup: [
            "CREATE TABLE usr (id INTEGER PRIMARY KEY, name TEXT)", "CREATE INDEX i ON usr (name)", "INSERT INTO usr VALUES (1, 'a')",
            "CREATE TABLE c (usr_id INTEGER REFERENCES usr (id))", "CREATE VIEW v AS SELECT name FROM usr",
        ], cleanup: []) { fixture in
            try await body(fixture, try await TableDesign.load(TableRef(name: "usr"), from: fixture.session.connection.introspector))
        }
    }

    /// The setting is what the library of macOS starts with.
    @Test(arguments: [true, false])
    func renamingATableKeepsKeysAndViewsOfOthers(isLegacy: Bool) async throws {
        try await withTables { fixture, original in
            try await fixture.rows("PRAGMA legacy_alter_table = \(isLegacy ? "ON" : "OFF")")
            var edited = original
            edited.name = "users"
            try await TableAlteration(original: original, edited: edited, driver: .sqlite).apply(on: fixture.session)
            #expect(try await fixture.rows("SELECT name FROM v") == [[.text("a")]])
            let child = try await fixture.detail(TableRef(name: "c"))
            #expect(child.foreignKeys.map(\.referencedTable) == ["users"])
            #expect(try await fixture.detail(TableRef(name: "users")).indexes.map(\.name) == ["i"])
            #expect(try await fixture.rows("PRAGMA legacy_alter_table") == [[.int(isLegacy ? 1 : 0)]])
        }
    }

    /// Applies `edit`, which SQLite refuses because of `object`, and expects
    /// the table, the setting and what `object` reads to be as before.
    private func expectRefusal(because object: String, others: [String], _ edit: @escaping (inout TableDesign) -> Void) async throws {
        for isLegacy in [true, false] {
            try await withTables { fixture, _ in
                for sql in others { try await fixture.rows(sql) }
                try await fixture.rows("PRAGMA legacy_alter_table = \(isLegacy ? "ON" : "OFF")")
                let original = try await TableDesign.load(TableRef(name: "usr"), from: fixture.session.connection.introspector)
                var edited = original
                edit(&edited)
                let alteration = TableAlteration(original: original, edited: edited, driver: .sqlite)
                let error = await #expect(throws: DriverError.self) { try await alteration.apply(on: fixture.session) }
                #expect(error?.localizedDescription.contains(object) == true)
                #expect(try await fixture.detail(TableRef(name: "usr")).columns.map(\.name) == ["id", "name", "note"])
                #expect(try await fixture.rows("PRAGMA legacy_alter_table") == [[.int(isLegacy ? 1 : 0)]])
            }
        }
    }

    /// With the setting that macOS starts with, SQLite removes the column and
    /// the next read of the view fails.
    @Test(arguments: [
        ("w", "CREATE VIEW w AS SELECT note FROM usr"),
        ("tr", "CREATE TRIGGER tr AFTER UPDATE ON usr BEGIN UPDATE c SET usr_id = 1 WHERE NEW.note = 'x'; END"),
    ])
    func aColumnThatAViewOrATriggerUsesStays(name: String, sql: String) async throws {
        try await expectRefusal(because: name, others: ["ALTER TABLE usr ADD COLUMN note TEXT", sql]) { design in
            design.columns.removeAll { $0.name == "note" }
        }
    }

    /// `outer` names the column of `inner`, which would be called `memo`.
    @Test func aRenamedColumnDoesNotBreakAViewOfAView() async throws {
        let views = ["CREATE VIEW inner_view AS SELECT * FROM usr", "CREATE VIEW outer_view AS SELECT note FROM inner_view"]
        try await expectRefusal(because: "outer_view", others: ["ALTER TABLE usr ADD COLUMN note TEXT"] + views) { design in
            for place in design.columns.indices where design.columns[place].name == "note" { design.columns[place].name = "memo" }
        }
    }

    @Test(arguments: [true, false])
    func aColumnThatNothingUsesGoes(isLegacy: Bool) async throws {
        try await withTables { fixture, _ in
            for sql in ["ALTER TABLE usr ADD COLUMN note TEXT", "PRAGMA legacy_alter_table = \(isLegacy ? "ON" : "OFF")"] {
                try await fixture.rows(sql)
            }
            let original = try await TableDesign.load(TableRef(name: "usr"), from: fixture.session.connection.introspector)
            #expect(original.dependents?.filter { $0.column == "note" } == [])
            #expect(original.dependents?.filter { $0.column == "name" }.map(\.name) == ["view v"])
            var edited = original
            edited.columns.removeAll { $0.name == "note" }
            edited.columns[1].name = "label"
            try await TableAlteration(original: original, edited: edited, driver: .sqlite).apply(on: fixture.session)
            #expect(try await fixture.detail(TableRef(name: "usr")).columns.map(\.name) == ["id", "label"])
            #expect(try await fixture.rows("SELECT * FROM v") == [[.text("a")]])
            #expect(try await fixture.rows("PRAGMA legacy_alter_table") == [[.int(isLegacy ? 1 : 0)]])
        }
    }

    /// Two alterations that wait while another one has turned the setting off
    /// must not take that for what they have to leave behind.
    @Test func alterationsThatWaitLeaveTheSettingAsItWas() async throws {
        try await withTables { fixture, users in
            let session = fixture.session
            try await fixture.rows("CREATE TABLE other (id INTEGER, note TEXT)")
            let other = try await TableDesign.load(TableRef(name: "other"), from: session.connection.introspector)
            var renamed = users
            var renamedOther = other
            renamed.columns[1].name = "label"
            renamedOther.columns[1].name = "memo"
            let alterations = [
                TableAlteration(original: users, edited: renamed, driver: .sqlite),
                TableAlteration(original: other, edited: renamedOther, driver: .sqlite),
            ]
            let waiting = try await session.alone(for: .schemaChange) { () async throws -> [Task<Int, any Error>] in
                try await fixture.rows("PRAGMA legacy_alter_table = OFF")
                // Detached, since a plain task would belong to this turn.
                let tasks = alterations.map { alteration in
                    Task.detached { try await alteration.apply(on: session) }
                }
                try await session.gate.untilQueued(2)
                try await fixture.rows("PRAGMA legacy_alter_table = ON")
                return tasks
            }
            for task in waiting { _ = try await task.value }
            #expect(try await fixture.detail(TableRef(name: "usr")).columns.map(\.name) == ["id", "label"])
            #expect(try await fixture.detail(TableRef(name: "other")).columns.map(\.name) == ["id", "memo"])
            #expect(try await fixture.rows("PRAGMA legacy_alter_table") == [[.int(1)]])
        }
    }

    @Test func aFailureLeavesAllTablesAndTheSettingAsTheyWere() async throws {
        try await withTables { fixture, original in
            try await fixture.rows("PRAGMA legacy_alter_table = ON")
            var edited = original
            edited.name = "users"
            let taken = TableDesign(name: "c", columns: [ColumnDesign(name: "id", type: "INTEGER")])
            await #expect(throws: DriverError.self) {
                try await TableAlteration(
                    original: SchemaDesign(tables: [original]), edited: SchemaDesign(tables: [edited, taken]), driver: .sqlite
                ).apply(on: fixture.session)
            }
            #expect(try await fixture.rows("SELECT name FROM usr") == [[.text("a")]])
            #expect(try await fixture.rows("PRAGMA legacy_alter_table") == [[.int(1)]])
        }
    }
}

/// Rows never lose the row they refer to, whether the removal is planned
/// together with a change of their table or of another one. What cannot be
/// done has to be blocked in the plan, before anybody can press Commit.
@Suite("Removed tables on SQLite")
struct SchemaDesignSQLiteRemovalTests {
    private static let contents = ["SELECT * FROM parents", "SELECT * FROM children", "SELECT * FROM others", "SELECT sql FROM sqlite_schema"]

    @Test(arguments: ["children", "others"], [true, false])
    func noRowIsLeftWithoutItsParent(changed: String, isEnforced: Bool) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-removal-\(UUID().uuidString).sqlite")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        try await AlterationFixture.run(.sqlite(path: url.path), setup: [
            "CREATE TABLE parents (id INTEGER PRIMARY KEY)", "INSERT INTO parents VALUES (1)",
            "CREATE TABLE children (id INTEGER PRIMARY KEY, amount TEXT, parent INTEGER REFERENCES parents (id))",
            "INSERT INTO children VALUES (1, '5', 1)",
            "CREATE TABLE others (id INTEGER PRIMARY KEY, amount TEXT)", "INSERT INTO others VALUES (1, '5')",
            "PRAGMA foreign_keys = \(isEnforced ? "ON" : "OFF")",
        ], cleanup: []) { fixture in
            let introspector = fixture.session.connection.introspector
            let parent = try await TableDesign.load(TableRef(name: "parents"), from: introspector)
            let table = try await TableDesign.load(TableRef(name: changed), from: introspector)
            let original = SchemaDesign(tables: [parent, table])
            var edited = original
            edited.tables[1].columns[1].type = "INTEGER"
            // Without the keys to it, where their table is at hand.
            edited = edited.removing(table: parent.id, of: original)
            var before: [[BerryValue]] = []
            for sql in Self.contents { before += try await fixture.rows(sql) }

            let alteration = TableAlteration(original: original, edited: edited, driver: .sqlite)
            #expect(alteration.plan.blocked == [BlockedEdit(subject: .table, name: "parents", reason: .removedBesideCopy)])
            await #expect(throws: BlockedEditsError.self) { try await alteration.apply(on: fixture.session) }
            var after: [[BerryValue]] = []
            for sql in Self.contents { after += try await fixture.rows(sql) }
            #expect(after == before)
            #expect(try await fixture.rows("PRAGMA foreign_key_check").isEmpty)
        }
    }
}

/// The gate asks for every statement a designer can plan.
@Suite("Schema design and the write gate")
struct SchemaDesignGateTests {
    @Test(arguments: [
        (DriverID.postgres, #"ALTER TABLE "a" RENAME TO "b""#), (.sqlite, #"ALTER TABLE "a" RENAME TO "b""#),
        (.postgres, #"ALTER TABLE "a" ALTER COLUMN "x" TYPE bigint, ALTER COLUMN "x" SET NOT NULL"#),
        (.postgres, #"ALTER TABLE "a" DROP CONSTRAINT "k""#),
        (.mysql, "ALTER TABLE `a`\n  RENAME TO `b`,\n  ADD COLUMN `x` int"), (.mysql, "ALTER TABLE `a` MODIFY COLUMN `x` bigint"),
        (.mysql, "ALTER TABLE `a` CHANGE COLUMN `x` `y` bigint"), (.mysql, "ALTER TABLE `a` DROP FOREIGN KEY `k`"),
        (.sqlserver, "EXEC sp_rename N'[a]', N'b', N'OBJECT'"), (.sqlserver, "ALTER TABLE [a] ALTER COLUMN [x] bigint NULL"),
        (.sqlserver, "ALTER TABLE [a] DROP CONSTRAINT [d]"), (.sqlserver, "ALTER TABLE [a] ADD CONSTRAINT [d] DEFAULT 1 FOR [x]"),
    ])
    func everyChangeIsAskedForOnProduction(driver: DriverID, sql: String) {
        let level = ProtectionGate.level(
            for: [DangerGuard.classify(sql, driver: driver)],
            policy: ProtectionPolicy(isProduction: true, softDeletionConfirms: true),
            target: WriteTarget(sessionID: UUID(), connectionName: "c", databaseName: "d", driver: driver)
        )
        #expect(level != .safe)
    }
}
