import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Changes that SQLite makes by copying the table, on a file.
@Suite("Copy of a SQLite table")
struct SQLiteRebuildTests {
    private static let orders = TableRef(name: "orders")
    private static let setup = [
        "CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)",
        "INSERT INTO customers VALUES (1, 'a'), (2, 'b')",
        """
        CREATE TABLE orders (
          id INTEGER PRIMARY KEY AUTOINCREMENT, -- never used twice
          code TEXT COLLATE NOCASE,
          price INT CHECK (price >= 0),
          twice INT GENERATED ALWAYS AS (price * 2) VIRTUAL,
          customer INT
        )
        """,
        "CREATE UNIQUE INDEX by_code ON orders (code) WHERE price > 0",
        "CREATE TABLE log (id INT)",
        "INSERT INTO orders (code, price, customer) VALUES ('007', 1, 1), ('x', 2, NULL), ('y', 3, 1)",
        "DELETE FROM orders WHERE code = 'y'",
        "CREATE TRIGGER logs AFTER INSERT ON orders BEGIN INSERT INTO log VALUES (NEW.id); END",
        "CREATE VIEW priced AS SELECT code, twice FROM orders",
        "CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INT REFERENCES orders (id) ON DELETE CASCADE)",
        "INSERT INTO lines VALUES (1, 1), (2, 2)",
    ]

    private func onFile(_ setup: [String] = SQLiteRebuildTests.setup, _ body: (AlterationFixture, String) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-copy-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await AlterationFixture.run(.sqlite(path: path), setup: setup, cleanup: []) { fixture in try await body(fixture, path) }
    }

    /// The alteration of `orders` by `edit`.
    private func alteration(
        _ fixture: AlterationFixture, of table: TableRef = SQLiteRebuildTests.orders, _ edit: (inout TableDesign) throws -> Void
    ) async throws -> TableAlteration {
        let original = try await TableDesign.load(table, from: fixture.session.connection.introspector)
        var edited = original
        try edit(&edited)
        return TableAlteration(original: original, edited: edited, driver: .sqlite)
    }

    private func update(_ name: String, in design: inout TableDesign, _ edit: (inout ColumnDesign) -> Void) throws {
        let place = try #require(design.columns.firstIndex { $0.name == name })
        edit(&design.columns[place])
    }

    private func retypeCode(_ fixture: AlterationFixture) async throws -> TableAlteration {
        try await alteration(fixture) { design in try update("code", in: &design) { $0.type = "INTEGER" } }
    }

    private func settings(_ fixture: AlterationFixture) async throws -> [[BerryValue]] {
        try await fixture.rows("PRAGMA foreign_keys") + fixture.rows("PRAGMA legacy_alter_table")
    }

    /// Everything in the file, to compare with later.
    private func contents(_ fixture: AlterationFixture) async throws -> [[BerryValue]] {
        var all = try await fixture.rows("SELECT type, name, sql FROM sqlite_schema ORDER BY type, name")
        for table in ["orders", "lines", "log", "sqlite_sequence"] { all += try await fixture.rows("SELECT * FROM \(table)") }
        return all
    }

    // MARK: What stays

    @Test(arguments: [true, false], [true, false])
    func aTypeChangeKeepsEverythingElse(hasForeignKeys: Bool, isLegacy: Bool) async throws {
        try await onFile { fixture, _ in
            try await fixture.rows("PRAGMA foreign_keys = \(hasForeignKeys ? "ON" : "OFF")")
            try await fixture.rows("PRAGMA legacy_alter_table = \(isLegacy ? "ON" : "OFF")")
            let before = try await settings(fixture)
            try await retypeCode(fixture).apply(on: fixture.session)

            #expect(try await settings(fixture) == before)
            #expect(try await fixture.rows("SELECT id, code, price, twice, customer FROM orders ORDER BY id") == [
                [.int(1), .int(7), .int(1), .int(2), .int(1)], [.int(2), .text("x"), .int(2), .int(4), .null],
            ])
            #expect(try await fixture.rows("SELECT id, order_id FROM lines ORDER BY id") == [[.int(1), .int(1)], [.int(2), .int(2)]])
            #expect(try await fixture.rows("SELECT code FROM priced WHERE twice = 4") == [[.text("x")]])
            let sql = try await fixture.rows("SELECT sql FROM sqlite_schema WHERE name = 'orders'").first?.first?.displayString ?? ""
            #expect(sql.contains("code INTEGER COLLATE NOCASE") && sql.contains("CHECK (price >= 0)") && sql.contains("-- never used twice"))
            let index = try await fixture.rows("SELECT sql FROM sqlite_schema WHERE name = 'by_code'").first?.first
            #expect(index == .text("CREATE UNIQUE INDEX by_code ON orders (code) WHERE price > 0"))
            #expect(try await fixture.rows("SELECT name FROM sqlite_schema WHERE name LIKE 'berrydb%'").isEmpty)
            // The trigger did not run for the copied rows, and a new row does
            // not get the number of the deleted one.
            #expect(try await fixture.rows("SELECT * FROM log").isEmpty)
            try await fixture.rows("INSERT INTO orders (code, price) VALUES ('z', 1)")
            #expect(try await fixture.rows("SELECT * FROM log") == [[.int(4)]])
        }
    }

    /// The words behind the columns come along, and a table without a row
    /// number is copied without one.
    @Test(arguments: [("WITHOUT ROWID", 1, 0), ("STRICT", 0, 1), ("STRICT, WITHOUT ROWID", 1, 1)] as [(String, Int64, Int64)])
    func aTableOfAnotherKindStaysOne(kind: String, isWithoutRowNumber: Int64, isStrict: Int64) async throws {
        let setup = [
            "CREATE TABLE stock (place TEXT NOT NULL, code TEXT NOT NULL, amount TEXT, PRIMARY KEY (place, code)) \(kind)",
            "INSERT INTO stock VALUES ('b', '1', '7'), ('a', '2', NULL)", "CREATE INDEX by_amount ON stock (amount)",
        ]
        try await onFile(setup) { fixture, _ in
            try await alteration(fixture, of: TableRef(name: "stock")) { design in
                try update("amount", in: &design) { $0.type = "INTEGER" }
            }.apply(on: fixture.session)
            #expect(try await fixture.rows("SELECT place, code, amount FROM stock ORDER BY place") == [
                [.text("a"), .text("2"), .null], [.text("b"), .text("1"), .int(7)],
            ])
            let kinds = try await fixture.rows("SELECT wr, strict FROM pragma_table_list WHERE name = 'stock'")
            #expect(kinds == [[.int(isWithoutRowNumber), .int(isStrict)]])
            #expect(try await fixture.rows("SELECT name FROM sqlite_schema WHERE sql LIKE 'CREATE INDEX%'") == [[.text("by_amount")]])
        }
    }

    /// The renames follow the copy, which goes by the old names.
    @Test func aTableIsRetypedAndRenamedAtOnce() async throws {
        try await onFile { fixture, _ in
            try await alteration(fixture) { design in
                design.name = "sales"
                try update("code", in: &design) { ($0.name, $0.type) = ("sku", "INTEGER") }
            }.apply(on: fixture.session)
            #expect(try await fixture.rows("SELECT sku FROM sales WHERE id = 1") == [[.int(7)]])
            #expect(try await fixture.detail(TableRef(name: "lines")).foreignKeys.map(\.referencedTable) == ["sales"])
            #expect(try await fixture.rows("SELECT * FROM priced").count == 2)
        }
    }

    // MARK: Keys

    @Test func aForeignKeyIsAddedAndRemoved() async throws {
        try await onFile { fixture, _ in
            try await alteration(fixture) { design in
                design.foreignKeys = [ForeignKeyDesign(column: "customer", referencedTable: "customers", referencedColumn: "id")]
            }.apply(on: fixture.session)
            #expect(try await fixture.detail(Self.orders).foreignKeys.map(\.referencedTable) == ["customers"])
            try await alteration(fixture) { $0.foreignKeys = [] }.apply(on: fixture.session)
            #expect(try await fixture.detail(Self.orders).foreignKeys.isEmpty)
            #expect(try await fixture.rows("SELECT id FROM orders").count == 2)
        }
    }

    /// Removing a key and adding one like it with another rule is one edit in
    /// the designer, and the text then holds both for a moment.
    @Test func aForeignKeyIsRemovedAndAddedAgain() async throws {
        let lines = TableRef(name: "lines")
        try await onFile { fixture, _ in
            try await alteration(fixture, of: lines) { design in
                design.foreignKeys = [
                    ForeignKeyDesign(column: "order_id", referencedTable: "orders", referencedColumn: "id", onDelete: .setNull),
                ]
            }.apply(on: fixture.session)
            let keys = try await fixture.rows("SELECT \"table\", \"to\", on_delete FROM pragma_foreign_key_list('lines')")
            #expect(keys == [[.text("orders"), .text("id"), .text("SET NULL")]])
            #expect(try await fixture.rows("SELECT id FROM lines").count == 2)
        }
    }

    @Test func aForeignKeyThatRowsBreakIsRefused() async throws {
        try await onFile { fixture, _ in
            try await fixture.rows("UPDATE orders SET customer = 9 WHERE id = 2")
            let before = try await contents(fixture)
            let added = try await alteration(fixture) { design in
                design.foreignKeys = [ForeignKeyDesign(column: "customer", referencedTable: "customers", referencedColumn: "id")]
            }
            await #expect(throws: TableRebuildError.brokenKey(table: "orders", parent: "customers", rows: 1)) {
                try await added.apply(on: fixture.session)
            }
            #expect(try await contents(fixture) == before)
        }
    }

    /// Rows that referred to nothing before are not the fault of the change.
    @Test func rowsThatWereBrokenBeforeAreLeftAlone() async throws {
        try await onFile { fixture, _ in
            try await fixture.rows("PRAGMA foreign_keys = OFF")
            try await fixture.rows("INSERT INTO lines VALUES (3, 99)")
            try await retypeCode(fixture).apply(on: fixture.session)
            #expect(try await fixture.rows("SELECT order_id FROM lines WHERE id = 3") == [[.int(99)]])
        }
    }

    @Test func aPrimaryKeyIsAddedAndMoved() async throws {
        let setup = ["CREATE TABLE plain (a INT, b TEXT)", "INSERT INTO plain VALUES (1, 'x'), (2, 'y')"]
        let plain = TableRef(name: "plain")
        try await onFile(setup) { fixture, _ in
            try await alteration(fixture, of: plain) { design in try update("a", in: &design) { $0.isPrimaryKey = true } }
                .apply(on: fixture.session)
            var columns = try await fixture.detail(plain).columns
            #expect(columns.map(\.isPrimaryKey) == [true, false] && columns.map(\.isNullable) == [false, true])
            try await alteration(fixture, of: plain) { design in
                try update("a", in: &design) { $0.isPrimaryKey = false }
                try update("b", in: &design) { $0.isPrimaryKey = true }
            }.apply(on: fixture.session)
            columns = try await fixture.detail(plain).columns
            #expect(columns.map(\.isPrimaryKey) == [false, true])
            #expect(try await fixture.rows("SELECT rowid, a, b FROM plain ORDER BY rowid") == [
                [.int(1), .int(1), .text("x")], [.int(2), .int(2), .text("y")],
            ])
        }
    }

    // MARK: A key that becomes the number of the row

    private static let users = TableRef(name: "users")

    private func users(_ fixture: AlterationFixture) async throws -> [[BerryValue]] {
        try await fixture.rows("SELECT * FROM users ORDER BY 2") + fixture.rows("SELECT sql FROM sqlite_schema WHERE name = 'users'")
    }

    /// SQLite would give these rows the next free number, with as many rows
    /// as before.
    @Test(arguments: [
        ("(id INT PRIMARY KEY, name TEXT)", "INTEGER", false), ("(id INTEGER, name TEXT, PRIMARY KEY (id, name))", "INTEGER", true),
        ("(id INTEGER, name TEXT)", "INTEGER", false), ("(id TEXT PRIMARY KEY, name TEXT)", "INTEGER", false),
    ])
    func aRowWithoutAKeyGetsNoNumber(definition: String, type: String, shrinks: Bool) async throws {
        try await onFile(["CREATE TABLE users \(definition)", "INSERT INTO users VALUES (5, 'a'), (NULL, 'b'), (NULL, 'c')"]) { fixture, _ in
            let before = try await users(fixture)
            let change = try await alteration(fixture, of: Self.users) { design in
                try update("id", in: &design) { ($0.type, $0.isPrimaryKey) = (type, true) }
                if shrinks { try update("name", in: &design) { $0.isPrimaryKey = false } }
            }
            await #expect(throws: TableRebuildError.nullValues(column: "id", table: "users")) { try await change.apply(on: fixture.session) }
            #expect(try await users(fixture) == before)
        }
    }

    /// 007 would become 7 and find no row that says 007 any more.
    @Test(arguments: ["'007'", "'1e3'", "' 9'", "'12345678901234567890'", "'x'", "x'38'"])
    func aKeyThatWouldBecomeAnotherIsRefused(value: String) async throws {
        try await onFile(["CREATE TABLE users (id TEXT PRIMARY KEY, name TEXT)", "INSERT INTO users VALUES ('8', 'a'), (\(value), 'b')"]) { fixture, _ in
            let before = try await users(fixture)
            let change = try await alteration(fixture, of: Self.users) { design in try update("id", in: &design) { $0.type = "INTEGER" } }
            let error = try await #require(throws: RowsInTheWayError.self) { try await change.apply(on: fixture.session) }
            #expect(error.requirement.rule == .sameKey(column: "id", isRowNumber: true))
            let list = try #require(error.requirement.queries?.list)
            let found = try await fixture.rows(list)
            #expect(found.count == 1 && found.first?.last == .text("b"))
            #expect(try await users(fixture) == before)
        }
    }

    @Test func aKeyThatStaysTheSameBecomesTheNumber() async throws {
        let setup = ["CREATE TABLE users (id TEXT PRIMARY KEY, name TEXT)", "INSERT INTO users VALUES ('8', 'a'), ('-3', 'b')"]
        try await onFile(setup) { fixture, _ in
            let change = try await alteration(fixture, of: Self.users) { design in try update("id", in: &design) { $0.type = "INTEGER" } }
            let risks = try change.plannedStatements(dialect: SQLiteDialect()).reduce(into: Set<ChangeRisk>()) { $0.formUnion($1.risks) }
            #expect(risks.isSuperset(of: [.rowsNumbered(column: "id"), .valuesConverted(column: "id")]))
            try await change.apply(on: fixture.session)
            #expect(try await fixture.rows("SELECT rowid, id, name FROM users ORDER BY id") == [
                [.int(-3), .int(-3), .text("b")], [.int(8), .int(8), .text("a")],
            ])
        }
    }

    /// Neither is the number of a row, and SQLite converts its values all the
    /// same. In a STRICT table ANY converts nothing.
    @Test(arguments: [
        ("(id TEXT PRIMARY KEY, name TEXT) WITHOUT ROWID", "INTEGER", false), ("(id TEXT, name TEXT, PRIMARY KEY (id, name))", "INTEGER", false),
        ("(id TEXT PRIMARY KEY, name TEXT) STRICT", "INT", false), ("(id TEXT PRIMARY KEY, name TEXT) STRICT", "ANY", true),
        ("(id TEXT PRIMARY KEY, name TEXT)", "BLOB", true),
    ])
    func aKeyOfAnotherKindKeepsItsValuesToo(definition: String, type: String, isKept: Bool) async throws {
        try await onFile(["CREATE TABLE users \(definition)", "INSERT INTO users VALUES ('007', 'a'), ('x', 'b')"]) { fixture, _ in
            func change() async throws -> TableAlteration {
                try await alteration(fixture, of: Self.users) { design in try update("id", in: &design) { $0.type = type } }
            }
            if isKept {
                try await change().apply(on: fixture.session)
            } else {
                let refused = try await change()
                let error = try await #require(throws: RowsInTheWayError.self) { try await refused.apply(on: fixture.session) }
                #expect(error.requirement.rule == .sameKey(column: "id", isRowNumber: false))
            }
            #expect(try await fixture.rows("SELECT id FROM users ORDER BY name") == [[.text("007")], [.text("x")]])
        }
    }

    /// REAL holds a whole number up to 2^53, and only some above it.
    @Test(arguments: [
        ("5", true), ("9007199254740992", true), ("-9223372036854775808", true),
        ("9007199254740993", false), ("9223372036854775807", false),
    ])
    func aNumberThatRealWouldRoundIsRefused(number: String, isKept: Bool) async throws {
        let table = "CREATE TABLE users (id INTEGER, name TEXT, PRIMARY KEY (id, name))"
        try await onFile([table, "INSERT INTO users VALUES (\(number), 'a')"]) { fixture, _ in
            let change = try await alteration(fixture, of: Self.users) { design in try update("id", in: &design) { $0.type = "REAL" } }
            if isKept {
                try await change.apply(on: fixture.session)
            } else {
                let error = try await #require(throws: RowsInTheWayError.self) { try await change.apply(on: fixture.session) }
                #expect(error.requirement.rule == .sameKey(column: "id", isRowNumber: false))
            }
            let kept = try await fixture.rows("SELECT typeof(id) FROM users WHERE id = \(number)")
            #expect(kept == [[.text(isKept ? "real" : "integer")]])
        }
    }

    /// The column was the number before, so there is nothing to ask.
    @Test func aNumberedTableIsNotAskedAgain() async throws {
        try await onFile { fixture, _ in
            let planned = try await retypeCode(fixture).plannedStatements(dialect: SQLiteDialect())
            #expect(SchemaServer(driver: .sqlite, version: nil).requirements(of: planned, dialect: SQLiteDialect()).allSatisfy { $0.isEmpty })
        }
    }

    // MARK: Without a copy

    /// SQLite 3.53 changes the NULL rule by itself.
    @Test func theNullRuleIsChangedDirectlyWhereSQLiteCan() async throws {
        try await onFile { fixture, _ in
            let change = try await alteration(fixture) { design in try update("code", in: &design) { $0.isNullable = false } }
            let source = try #require(change.original.tables.first?.rebuildSource)
            let isDirect = source.changesNullRule
            let copies = change.plan.changes.contains { if case .rebuildTable = $0 { true } else { false } }
            #expect(copies != isDirect)
            if isDirect {
                #expect(try change.statements(dialect: SQLiteDialect()) == [#"ALTER TABLE "orders" ALTER COLUMN "code" SET NOT NULL"#])
            }
            try await change.apply(on: fixture.session)
            #expect(try await fixture.detail(Self.orders).columns.first { $0.name == "code" }?.isNullable == false)
        }
    }

    // MARK: What leaves the table as it was

    @Test func rowsWithoutAValueStopTheChange() async throws {
        try await onFile { fixture, _ in
            let before = try await contents(fixture)
            for type in ["INT", "TEXT"] {
                let required = try await alteration(fixture) { design in
                    try update("customer", in: &design) { ($0.type, $0.isNullable) = (type, false) }
                }
                await #expect(throws: TableRebuildError.nullValues(column: "customer", table: "orders")) {
                    try await required.apply(on: fixture.session)
                }
            }
            #expect(try await contents(fixture) == before)
        }
    }

    /// Stops before each statement in turn.
    @Test func aStopAtAnyStepLeavesTheTable() async throws {
        try await onFile { fixture, _ in
            try await fixture.rows("PRAGMA foreign_keys = ON")
            let before = try await contents(fixture)
            let settingsBefore = try await settings(fixture)
            let change = try await retypeCode(fixture)
            let count = try change.statements(dialect: SQLiteDialect()).count
            // The first two are the settings, which come before the steps.
            for place in 2..<count {
                let session = fixture.session
                let run = Task {
                    try await change.apply(on: session) { step in
                        if step == place { withUnsafeCurrentTask { task in task?.cancel() } }
                    }
                }
                await #expect(throws: (any Error).self, "step \(place)") { try await run.value }
                #expect(try await contents(fixture) == before, "step \(place)")
                #expect(try await settings(fixture) == settingsBefore, "step \(place)")
            }
        }
    }

    @Test func aFullDiskLeavesTheTable() async throws {
        let rows = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) "
        try await onFile(Self.setup + [rows + "INSERT INTO orders (price) SELECT i FROM n"]) { fixture, _ in
            let before = try await contents(fixture)
            let settingsBefore = try await settings(fixture)
            let pages = try await fixture.rows("PRAGMA page_count").first?.first?.displayString ?? ""
            try await fixture.rows("PRAGMA max_page_count = \(pages)")
            let change = try await retypeCode(fixture)
            await #expect(throws: (any Error).self) { try await change.apply(on: fixture.session) }
            #expect(try await contents(fixture) == before)
            #expect(try await settings(fixture) == settingsBefore)
        }
    }

    @Test func anOpenTransactionAndALockedFileRefuseTheChange() async throws {
        try await onFile { fixture, path in
            let before = try await contents(fixture)
            let change = try await retypeCode(fixture)
            try await fixture.rows("BEGIN")
            await #expect(throws: TableRebuildError.transactionOpen) { try await change.apply(on: fixture.session) }
            try await fixture.rows("ROLLBACK")

            let other = try await SQLiteDriver().connect(.sqlite(path: path))
            for try await _ in other.execute("BEGIN IMMEDIATE") {}
            await #expect(throws: TableRebuildError.fileLocked) { try await change.apply(on: fixture.session) }
            for try await _ in other.execute("ROLLBACK") {}
            await other.close()
            #expect(try await contents(fixture) == before)
        }
    }

    /// The copy is made from the texts, so a trigger added meanwhile would be
    /// lost.
    @Test func aTriggerAddedMeanwhileIsNoticed() async throws {
        try await onFile { fixture, _ in
            let change = try await retypeCode(fixture)
            try await fixture.rows("CREATE TRIGGER later AFTER DELETE ON orders BEGIN DELETE FROM log; END")
            await #expect(throws: TableChangedError.self) { try await change.apply(on: fixture.session) }
        }
    }

    // MARK: What is blocked

    private func reasons(
        _ setup: [String], of name: String, column: String, _ edit: @escaping (inout ColumnDesign) -> Void
    ) async throws -> [BlockedEdit.Reason] {
        var found: [BlockedEdit.Reason] = []
        try await onFile(setup) { fixture, _ in
            let blocked = try await alteration(fixture, of: TableRef(name: name)) { design in try update(column, in: &design, edit) }
            found = blocked.plan.blocked.map(\.reason)
            #expect(blocked.plan.changes.isEmpty)
            let original = try #require(blocked.original.tables.first)
            let edited = try #require(blocked.edited.tables.first)
            #expect(blocked.plan.blocked.first?.reverted(in: edited, original: original) == original)
        }
        return found
    }

    @Test func whatCannotBeCopiedIsBlocked() async throws {
        let virtual = ["CREATE VIRTUAL TABLE notes USING fts5(body)"]
        #expect(try await reasons(virtual, of: "notes", column: "body") { $0.type = "INT" } == [.tableIsVirtual])
        let temporary = Self.setup + ["CREATE TEMP TRIGGER t AFTER INSERT ON main.orders BEGIN SELECT 1; END"]
        #expect(try await reasons(temporary, of: "orders", column: "code") { $0.type = "INT" } == [.temporaryObject])
        #expect(try await reasons(Self.setup, of: "orders", column: "id") { $0.type = "TEXT" } == [.numbersItself("id")])
        #expect(try await reasons(Self.setup, of: "orders", column: "code") { $0.type = "INT) STRICT --" }
            == [.columnHas("INT) STRICT --")])
    }

    /// The keys are switched off during a copy, so SQLite would remove a table
    /// that rows of others need. Alone it can go.
    @Test func noTableIsRemovedBesideACopy() async throws {
        try await onFile { fixture, _ in
            let before = try await contents(fixture)
            let copy = try await retypeCode(fixture).plan.changes
            let plan = SchemaChangePlan(changes: copy + [.dropTable(TableRef(name: "customers"), TableSpec(columns: []))])
            let planned = try #require(DriverID.sqlite.schemaChangeEmitter).statements(for: plan, dialect: SQLiteDialect())
            let approval = try await QueryService.authorization(for: planned.map(\.sql), on: fixture.session, given: nil)
            defer { approval.finish() }
            let run = SQLiteRebuildRun(session: fixture.session, planned: planned, approval: approval, check: {}, onStep: nil)
            await #expect(throws: TableRebuildError.tableRemoved("customers")) { try await run.run() }
            #expect(try await contents(fixture) == before)
        }
    }

    /// Lines refer to the number of an order, which would not be a key then.
    @Test func aKeyThatOthersReferToIsBlocked() async throws {
        try await onFile { fixture, _ in
            let moved = try await alteration(fixture) { design in
                try update("id", in: &design) { $0.isPrimaryKey = false }
                try update("code", in: &design) { $0.isPrimaryKey = true }
            }
            #expect(moved.plan.blocked.map(\.reason).contains(.keyReferenced(by: ["lines"])))
        }
    }

    /// The key of the copy follows the table that gets another name.
    @Test func aCopyAndARenamedParentRunAtOnce() async throws {
        try await onFile { fixture, _ in
            let introspector = fixture.session.connection.introspector
            let lines = try await TableDesign.load(TableRef(name: "lines"), from: introspector)
            let orders = try await TableDesign.load(Self.orders, from: introspector)
            let original = SchemaDesign(tables: [lines, orders])
            var edited = original
            try update("order_id", in: &edited.tables[0]) { $0.type = "BIGINT" }
            edited.tables[1].name = "sales"
            let both = TableAlteration(original: original, edited: edited, driver: .sqlite)
            #expect(both.plan.blocked.isEmpty)
            try await both.apply(on: fixture.session, namesFailure: true)
            let keys = try await fixture.rows("SELECT \"table\" FROM pragma_foreign_key_list('lines')")
            #expect(keys == [[.text("sales")]])
            let joined = try await fixture.rows("SELECT count(*) FROM lines JOIN sales ON order_id = sales.id")
            #expect(joined == [[.int(2)]])
            let broken = try await fixture.rows("PRAGMA foreign_key_check")
            #expect(broken.isEmpty)
        }
    }

    /// Nobody knows whether the copy is there, unless the COMMIT was refused.
    @Test(arguments: [
        (DriverError.connectionLost("gone"), true), (DriverError.cancelled, true),
        (DriverError.queryFailed(message: "disk full", code: 13), false),
    ])
    func aCommitWithoutAnAnswerIsSaidToBeOne(_ failure: DriverError, isOpen: Bool) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("foreign_keys", columns: ["foreign_keys"], rows: [[.int(0)]]),
            .rows("legacy_alter_table", columns: ["legacy_alter_table"], rows: [[.int(1)]]),
            .fails("COMMIT", with: failure),
        ])
        await connection.reportServerTransactionState(.none)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: SQLiteDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let planned = [PlannedStatement(sql: "CREATE TABLE a (x TEXT)")]
        let approval = try await QueryService.authorization(for: planned.map(\.sql), on: session, given: nil)
        defer { approval.finish() }
        let run = SQLiteRebuildRun(session: session, planned: planned, approval: approval, check: {}, onStep: nil, namesFailure: true)
        let error = await #expect(throws: (any Error).self) { _ = try await run.run() }
        #expect((error is UnconfirmedApplyError) == isOpen)
        #expect(connection.statements.contains("BEGIN IMMEDIATE"))
    }

    // MARK: The review

    @Test func theReviewListsEveryStep() async throws {
        try await onFile { fixture, _ in
            let change = try await retypeCode(fixture)
            let planned = try change.plannedStatements(dialect: SQLiteDialect())
            let sqls = planned.map(\.sql)
            #expect(sqls.prefix(2) == ["PRAGMA foreign_keys = OFF", "PRAGMA legacy_alter_table = ON"])
            let steps = [
                "CREATE TABLE \"berrydb_new_orders\"", "INSERT OR ABORT INTO", "DELETE FROM sqlite_sequence", "INSERT INTO sqlite_sequence",
                "DROP TABLE \"orders\"", "ALTER TABLE \"berrydb_new_orders\" RENAME TO \"orders\"", "CREATE UNIQUE INDEX by_code",
                "CREATE TRIGGER logs", "PRAGMA foreign_key_check(\"orders\")", "PRAGMA foreign_key_check(\"lines\")",
            ]
            #expect(sqls.count == steps.count + 2)
            for (sql, step) in zip(sqls.dropFirst(2), steps) { #expect(sql.hasPrefix(step), "\(sql)") }
            #expect(planned.reduce(into: Set<ChangeRisk>()) { $0.formUnion($1.risks) } == [.tableCopied, .valuesConverted(column: "code")])

            let server = SchemaServer(driver: .sqlite, version: "3.54.0")
            let costs = server.costs(of: planned, storage: [Self.orders: "wal"])
            #expect(costs[0] == nil && costs[3] == StatementCost(blocked: .writes, work: .writesRows))
            #expect(ChangedName.all(in: planned) == [ChangedName(table: Self.orders, column: "code")])
            // It is asked about as removing a table is.
            let open = fixture.session
            let production = Session(
                id: UUID(), profileID: nil, isProduction: true, config: open.config, connection: open.connection,
                capabilities: open.capabilities, dialect: open.dialect, driverDisplayName: "Production", tunnel: nil,
                recordHistory: false
            )
            for session in [open, production] {
                let removing = QueryService.level(of: ["DROP TABLE orders"], on: session)
                #expect(Self.strictness(of: removing) > 0)
                #expect(Self.strictness(of: QueryService.level(of: sqls, on: session)) >= Self.strictness(of: removing))
            }
            #expect(Self.strictness(of: QueryService.level(of: sqls, on: production)) == 2)
        }
    }

    private static func strictness(of level: DangerLevel) -> Int {
        switch level {
        case .safe: 0
        case .confirm: 1
        case .typedConfirm: 2
        }
    }

    /// `b` takes the name that `a` gives up, and the copy of `a` is still
    /// about `a`.
    @Test func aCopyIsAskedByTheNameOfNow() throws {
        let (a, b) = (TableRef(name: "a"), TableRef(name: "b"))
        let source = SQLiteTableSource(sql: "CREATE TABLE a (x TEXT)", writtenColumns: ["x"], temporaryName: "berrydb_new_a")
        let required = SchemaChange.alterColumn(
            a, from: ColumnSpec(name: "x", type: "TEXT"), to: ColumnSpec(name: "x", type: "TEXT", isNullable: false)
        )
        let copy = SchemaChange.rebuildTable(
            a, TableRebuild(source: source, sql: "CREATE TABLE a (x TEXT NOT NULL)", changes: [required])
        )
        let plan = SchemaChangePlan(changes: [copy, .renameTable(a, to: "c"), .renameTable(b, to: "a")])
        let planned = try #require(DriverID.sqlite.schemaChangeEmitter).statements(for: plan, dialect: SQLiteDialect())
        let requirements = SchemaServer(driver: .sqlite, version: nil).requirements(of: planned, dialect: SQLiteDialect()).flatMap { $0 }
        #expect(requirements.map(\.tableNow) == [a])
        #expect(requirements.first?.queries?.first == #"SELECT 1 FROM "a" WHERE "x" IS NULL LIMIT 1"#)
        #expect(ChangedName.all(in: planned) == [ChangedName(table: a, column: nil), ChangedName(table: b, column: nil)])
    }
}
