import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

/// What each engine's manual says a change does to others and to the rows.
@Suite("Cost of a schema change")
struct SchemaChangeCostTests {
    private static let orders = TableRef(database: "shop", name: "orders")
    private static let index = SchemaChange.createIndex(orders, IndexSpec(name: "by_total", columns: ["total"]))

    private func statement(_ changes: SchemaChange..., sql: String = "x") -> PlannedStatement { PlannedStatement(sql: sql, changes: changes) }

    private func cost(
        _ change: SchemaChange, on driver: DriverID, _ version: String?, storage: String? = nil, sql: String = "x"
    ) -> StatementCost? {
        let server = SchemaServer(driver: driver, version: version)
        let stored: [TableRef: String] = storage.map { [Self.orders: $0] } ?? [:]
        return server.costs(of: [statement(change, sql: sql)], storage: stored).first ?? nil
    }

    @Test func aNewIndexBlocksWritesWhereItDoes() {
        let blocksWrites = StatementCost(blocked: .writes, work: .readsRows)
        let blocksNobody = StatementCost(blocked: .nothing, work: .readsRows)
        #expect(cost(Self.index, on: .postgres, "16.4 (Debian 16.4-1.pgdg120+1)") == blocksWrites)
        #expect(cost(Self.index, on: .sqlserver, "16.0.4135.4") == blocksWrites)
        #expect(cost(Self.index, on: .mysql, "8.4.13", storage: "InnoDB") == blocksNobody)
        #expect(cost(Self.index, on: .mysql, "11.8.10-MariaDB-log", storage: "InnoDB") == blocksNobody)
        #expect(cost(Self.index, on: .sqlite, "3.54.0", storage: "wal") == blocksWrites)
        #expect(cost(Self.index, on: .sqlite, "3.54.0", storage: "delete") == StatementCost(blocked: .everything, work: .readsRows))
    }

    /// Nothing is made up for what was not read or is not documented.
    @Test func whatIsNotKnownIsSaidToBeUnknown() {
        #expect(cost(Self.index, on: .postgres, nil) == .unknown)
        #expect(cost(Self.index, on: .postgres, "11.22") == .unknown)
        #expect(cost(Self.index, on: .mysql, "8.4.13") == .unknown)
        #expect(cost(Self.index, on: .mysql, "8.4.13", storage: "MyISAM") == .unknown)
        #expect(cost(Self.index, on: .mysql, "5.7.44", storage: "InnoDB") == .unknown)
        #expect(cost(Self.index, on: .libsql, "3.45.1") == .unknown)
        #expect(cost(Self.index, on: .sqlite, "3.54.0")?.blocked == nil)
        let renamed = SchemaChange.renameTable(Self.orders, to: "sales")
        #expect(cost(renamed, on: .sqlserver, "16.0.4135.4") == .unknown)
    }

    @Test func aVersionIsReadFromTheServersText() {
        #expect(SchemaServer(driver: .mysql, version: "5.5.5-10.11.6-MariaDB-1:10.11.6+maria~ubu2204").version == [10, 11, 6])
        #expect(SchemaServer(driver: .mysql, version: "8.0.36-28").version == [8, 0, 36])
        #expect(SchemaServer(driver: .postgres, version: "19beta1").version == [19])
        #expect(SchemaServer(driver: .postgres, version: "19.0").isAtLeast(12))
        #expect(!SchemaServer(driver: .mysql, version: "8.0.11").isAtLeast(8, 0, 12))
        #expect(SchemaServer(driver: .postgres, version: "20.1").isNewerThanRules)
        #expect(!SchemaServer(driver: .postgres, version: "19.0").isNewerThanRules)
        #expect(!SchemaServer(driver: .postgres, version: nil).isNewerThanRules)
    }

    @Test func aNewTableAndItsIndexCostNothing() {
        let spec = TableSpec(columns: [ColumnSpec(name: "id", type: "int")])
        let statements = [statement(.createTable(Self.orders, spec)), statement(Self.index)]
        let server = SchemaServer(driver: .postgres, version: "16.4")
        #expect(server.costs(of: statements) == [nil, nil])
        #expect(server.requirements(of: statements, dialect: PostgresDialect()).allSatisfy { $0.isEmpty })
        #expect(SchemaServer.tables(before: statements).isEmpty)
    }

    @Test func aStatementCostsWhatItsWorstPartDoes() {
        let retyped = SchemaChange.alterColumn(
            Self.orders, from: ColumnSpec(name: "total", type: "int"), to: ColumnSpec(name: "total", type: "bigint")
        )
        let server = SchemaServer(driver: .mysql, version: "8.4.13")
        let storage = [Self.orders: "InnoDB"]
        #expect(server.costs(of: [statement(Self.index, retyped)], storage: storage) == [StatementCost(blocked: .writes, work: .writesRows)])
        // An unknown part is not hidden by a harmless one.
        let added = SchemaChange.addColumn(Self.orders, ColumnSpec(name: "note", type: "text"))
        #expect(server.costs(of: [statement(Self.index, added)], storage: storage) == [StatementCost(blocked: .nothing, work: nil)])
    }

    private static let users = TableRef(database: "shop", name: "users")
    private static let otherIndex = SchemaChange.createIndex(users, IndexSpec(name: "by_name", columns: ["name"]))

    private func blocked(
        _ statements: [PlannedStatement], on driver: DriverID, _ version: String
    ) -> [StatementCost.Blocked?] {
        let storage = [Self.orders: "InnoDB", Self.users: "InnoDB"]
        return SchemaServer(driver: driver, version: version).costs(of: statements, storage: storage).map { $0?.blocked }
    }

    /// The statements share a transaction, which gives no lock back before
    /// its end. Another table is not held by it.
    @Test func aLockLastsUntilTheCommonEnd() {
        let added = SchemaChange.addColumn(Self.orders, ColumnSpec(name: "note", type: "int"))
        let planned = [statement(added), statement(Self.index), statement(Self.otherIndex)]
        #expect(blocked(planned, on: .sqlserver, "16.0.4135.4") == [.everything, .everything, .writes])
        #expect(blocked(planned, on: .postgres, "16.4") == [.everything, .everything, .writes])
        #expect(blocked(planned, on: .mysql, "8.4.13") == [.nothing, .nothing, .nothing])
        // Each step is a transaction of its own.
        let build = PlannedStatement(sql: "x", changes: [Self.index], online: .concurrentIndex(Self.orders))
        #expect(blocked([statement(added), build], on: .postgres, "16.4") == [.everything, .nothing])
        // What the first one takes is not documented.
        let renamed = SchemaChange.renameIndex(Self.orders, from: "a", to: "b")
        #expect(blocked([statement(renamed), statement(Self.index)], on: .sqlserver, "16.0.4135.4") == [nil, nil])
    }

    private static let keysBuiltOnline: [(isPrimary: Bool, isClustered: Bool?, kept: StatementCost.Blocked?)] = [
        (true, nil, .everything), (true, true, .everything), (true, false, nil),
        (false, nil, nil), (false, true, .everything), (false, false, nil),
    ]

    /// An online build ends with a lock, and the statements after it run
    /// while others wait for that one.
    @Test func theLastLockOfAnOnlineBuildCountsForWhatFollows() {
        func online(_ change: SchemaChange) -> PlannedStatement { PlannedStatement(sql: "x", changes: [change], online: .onlineOrRefused) }
        let key = SchemaChange.addKey(Self.orders, KeySpec(name: "k", columns: ["code"], isClustered: false))
        let version = "16.0.4135.4"
        #expect(blocked([online(Self.index), online(key)], on: .sqlserver, version) == [.nothing, .writes])
        // The manual names two locks for the end of a key that is not
        // clustered, which a unique constraint is unless it says so.
        #expect(blocked([online(key), online(Self.index)], on: .sqlserver, version) == [.nothing, nil])
        for (isPrimary, isClustered, kept) in Self.keysBuiltOnline {
            let key = SchemaChange.addKey(Self.orders, KeySpec(name: "k", columns: ["code"], isPrimary: isPrimary, isClustered: isClustered))
            #expect(blocked([online(key), online(Self.index)], on: .sqlserver, version) == [.nothing, kept], "\(isPrimary) \(String(describing: isClustered))")
        }
        #expect(blocked([online(key), online(Self.otherIndex)], on: .sqlserver, version) == [.nothing, .nothing])
    }

    private static let typeChanges: [(String, String, Bool, StatementCost.Work)] = [
        ("varchar(20)", "varchar(40)", true, .definition), ("varchar(20)", "text", true, .definition),
        ("integer", "bigint", true, .writesRows), ("numeric(10,2)", "numeric(8,2)", true, .writesRows),
        ("text", "text", false, .readsRows),
    ]

    @Test(arguments: typeChanges)
    func postgresWritesTheTableAgainOnlyForSomeTypes(old: String, new: String, isNullable: Bool, work: StatementCost.Work) {
        let change = SchemaChange.alterColumn(
            Self.orders, from: ColumnSpec(name: "a", type: old), to: ColumnSpec(name: "a", type: new, isNullable: isNullable)
        )
        #expect(cost(change, on: .postgres, "19.0") == StatementCost(blocked: .everything, work: work))
    }

    @Test func aDefaultThatIsWorkedOutForEachRowIsNotCalledHarmless() {
        func work(_ type: String, _ value: String?) -> StatementCost.Work? {
            cost(.addColumn(Self.orders, ColumnSpec(name: "a", type: type, defaultValue: value)), on: .postgres, "16.4")?.work
        }
        #expect(work("integer", nil) == .definition)
        #expect(work("integer", "0") == .definition)
        #expect(work("timestamptz", "now()") == .definition)
        #expect(work("uuid", "gen_random_uuid()") == nil)
        #expect(work("bigserial", nil) == .writesRows)
        #expect(work("shop.price", nil) == nil)
        // STORED stands behind the expression, whatever that holds.
        #expect(work("integer[] GENERATED ALWAYS AS (ARRAY[ARRAY[1, id], ARRAY[3, 4]]) STORED", nil) == .writesRows)
    }

    @Test func aLongerTextIsWrittenAgainOnlyWhereItsLengthTakesMoreBytes() {
        #expect(ColumnTypeRules.isLongerInPlace(from: "varchar(20)", to: "varchar(60)") == true)
        #expect(ColumnTypeRules.isLongerInPlace(from: "varchar(300)", to: "varchar(400)") == true)
        #expect(ColumnTypeRules.isLongerInPlace(from: "varchar(60)", to: "varchar(100)") == nil)
        #expect(ColumnTypeRules.isLongerInPlace(from: "varchar(60)", to: "varchar(20)") == false)
        #expect(ColumnTypeRules.isLongerInPlace(from: "int", to: "bigint") == false)
    }

    @Test func theParentOfAKeyWaitsTooOnPostgres() {
        let key = ForeignKeySpec(column: "user_id", referencedTable: "users", referencedColumn: "id")
        let (added, dropped) = (statement(.addForeignKey(Self.orders, key)), statement(.dropForeignKey(Self.orders, key)))
        let own = statement(.addForeignKey(Self.users, key))
        let server = SchemaServer(driver: .postgres, version: "16.4")
        let (toWrite, toUse) = (WaitingTable(table: Self.users, blocked: .writes), WaitingTable(table: Self.users, blocked: .everything))
        #expect(server.otherTablesWaiting(in: [added, own, dropped]) == [[toWrite], [], [toUse]])
        #expect(SchemaServer(driver: .sqlserver, version: "16.0").otherTablesWaiting(in: [added, dropped]) == [[], []])
        // The lock on the parent lasts until the common end as well.
        #expect(server.otherTablesWaiting(in: [dropped, added]) == [[toUse], [toUse]])
        #expect(blocked([dropped, statement(Self.otherIndex)], on: .postgres, "16.4") == [.everything, .everything])
    }
}

/// The rows a change needs, and looking for one that is in its way.
@Suite("Rows in the way of a schema change", .serialized)
struct RowRequirementTests {
    private static let orders = TableRef(name: "orders")

    private func requirement(
        _ changes: [SchemaChange], on driver: DriverID = .sqlite, dialect: any SQLDialect = SQLiteDialect()
    ) throws -> RowRequirement {
        let statements = changes.map { PlannedStatement(sql: "x", changes: [$0]) }
        let all = SchemaServer(driver: driver, version: nil).requirements(of: statements, dialect: dialect).flatMap { $0 }
        return try #require(all.first)
    }

    private func onFile(_ setup: [String], _ body: (AlterationFixture, PlanRouter) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-rows-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await AlterationFixture.run(.sqlite(path: path), setup: setup, cleanup: []) { fixture in
            let router = PlanRouter.unhurried()
            try await body(fixture, router)
            await router.closeAll()
        }
    }

    private static let unique = SchemaChange.createIndex(orders, IndexSpec(name: "u", columns: ["code"], isUnique: true))
    private static let required = SchemaChange.alterColumn(
        orders, from: ColumnSpec(name: "note", type: "TEXT"), to: ColumnSpec(name: "note", type: "TEXT", isNullable: false)
    )
    private static let key = SchemaChange.addForeignKey(
        orders, ForeignKeySpec(column: "user_id", referencedTable: "users", referencedColumn: "id")
    )

    @Test func rowsInTheWayAreFound() async throws {
        let setup = [
            "CREATE TABLE users (id INTEGER PRIMARY KEY)", "INSERT INTO users VALUES (1)",
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, code TEXT, note TEXT, user_id INT)",
            "INSERT INTO orders (code, note, user_id) VALUES (NULL, 'a', NULL), (NULL, 'b', 1), ('x', 'c', 1)",
        ]
        try await onFile(setup) { fixture, router in
            let changes = [Self.unique, Self.required, Self.key]
            for change in changes {
                #expect(await router.check(try requirement([change]), rows: 3, on: fixture.session) == .noneFound, "\(change)")
            }
            try await fixture.rows("INSERT INTO orders (code, note, user_id) VALUES ('x', NULL, 9)")
            for change in changes {
                #expect(await router.check(try requirement([change]), rows: 4, on: fixture.session) == .found, "\(change)")
            }
            let required = SchemaChange.addColumn(Self.orders, ColumnSpec(name: "n", type: "INT", isNullable: false))
            #expect(await router.check(try requirement([required]), rows: nil, on: fixture.session) == .found)
        }
    }

    @Test func whatWasNotLookedAtIsNotCalledClean() async throws {
        try await onFile(["CREATE TABLE orders (id INTEGER PRIMARY KEY, code TEXT)"]) { fixture, router in
            let unique = try requirement([Self.unique])
            #expect(await router.check(unique, rows: 2_000_000, on: fixture.session) == .notChecked(.tooManyRows))
            try await fixture.rows("BEGIN")
            #expect(await router.check(unique, rows: 1, on: fixture.session) == .notChecked(.openTransaction))
            try await fixture.rows("ROLLBACK")
            #expect(await router.check(unique, rows: 1, on: fixture.session) == .noneFound)
            let missing = SchemaChange.createIndex(TableRef(name: "gone"), IndexSpec(name: "u", columns: ["a"], isUnique: true))
            guard case .notChecked(.failed) = await router.check(try requirement([missing]), rows: 1, on: fixture.session) else {
                Issue.record("a table that cannot be read passed for one without such rows")
                return
            }
        }
    }

    @Test func aColumnOfTheSameReviewIsNotAsked() throws {
        let added = SchemaChange.addColumn(Self.orders, ColumnSpec(name: "code", type: "TEXT"))
        #expect(try requirement([added, Self.unique]).queries == nil)
    }

    @Test func theQueriesUseTheNamesOfNow() throws {
        let new = TableRef(name: "sales")
        let changes: [SchemaChange] = [
            .renameTable(Self.orders, to: "sales"), .renameColumn(new, from: "code", to: "sku"),
            .createIndex(new, IndexSpec(name: "u", columns: ["sku"], isUnique: true)),
        ]
        let found = try requirement(changes)
        #expect(found.rule == .unique(columns: ["sku"]))
        #expect(found.tableNow == Self.orders)
        #expect(found.queries?.first == #"SELECT 1 FROM "orders" WHERE "code" IS NOT NULL GROUP BY "code" HAVING COUNT(*) > 1 LIMIT 1"#)
    }

    /// There NULL is a value that two rows cannot share.
    @Test func sqlServerCountsNullAsAValue() throws {
        let found = try requirement([Self.unique], on: .sqlserver, dialect: SQLServerDialect())
        #expect(found.queries?.first == "SELECT TOP (1) 1 FROM [orders] GROUP BY [code] HAVING COUNT(*) > 1")
    }

    @Test func innoDBFillsARequiredColumnItself() {
        let added = PlannedStatement(sql: "x", changes: [.addColumn(Self.orders, ColumnSpec(name: "n", type: "int", isNullable: false))])
        #expect(SchemaServer(driver: .mysql, version: "8.4.13").requirements(of: [added], dialect: MySQLDialect()) == [[]])
        #expect(SchemaServer(driver: .postgres, version: "16").requirements(of: [added], dialect: PostgresDialect()).flatMap { $0 }.count == 1)
    }

    /// MySQL from 8.0 on answers 0 for each number of such a table, MariaDB
    /// gives no number of rows.
    @Test func unopenedMyISAMTableHasNoRows() throws {
        func read(_ rows: BerryValue, largest: Int64, version: String) throws -> SchemaFacts.Table {
            let answer = ActivityRows(
                columns: ["table_schema", "table_name", "table_rows", "bytes", "storage", "largest_size", "version"],
                rows: [[.text("shop"), .text("orders"), rows, .int(0), .text("MyISAM"), .int(largest), .text(version)]]
            )
            var table = SchemaFacts.Table()
            table.take(try #require(answer.records.first), isCounted: false)
            return table
        }
        #expect(try read(.int(0), largest: 0, version: "8.4.13") == SchemaFacts.Table(storage: "MyISAM"))
        #expect(try read(.null, largest: 0, version: "11.8.10-MariaDB") == SchemaFacts.Table(storage: "MyISAM"))
        let opened = SchemaFacts.Table(rows: 0, bytes: 0, storage: "MyISAM")
        #expect(try read(.int(0), largest: 1_970_324_836_974_591, version: "8.4.13") == opened)
        #expect(try read(.int(0), largest: 0, version: "11.8.10-MariaDB") == opened)
    }

    @Test func theFactsOfAFileAreCounted() async throws {
        let setup = ["PRAGMA journal_mode = WAL", "CREATE TABLE orders (id INTEGER PRIMARY KEY)", "INSERT INTO orders VALUES (1), (2)"]
        try await onFile(setup) { fixture, router in
            let server = SchemaServer(driver: .sqlite, version: nil)
            let facts = await router.schemaFacts(of: [Self.orders], on: fixture.session, server: server)
            #expect(facts.tables[Self.orders]?.rows == 2)
            #expect(facts.tables[Self.orders]?.isCounted == true)
            #expect(facts.tables[Self.orders]?.storage == "wal")
            #expect(facts.replicas == nil)
        }
    }
}

/// Who uses the names that a change touches.
@Suite("Reach of a schema change")
struct SchemaReachTests {
    private static let orders = TableRef(database: "shop", name: "orders")
    private static let users = TableRef(database: "shop", name: "users")
    private static let objects = [
        SchemaObject(kind: .table, name: "orders", database: "shop"), SchemaObject(kind: .table, name: "users", database: "shop"),
        SchemaObject(kind: .view, name: "open_orders", database: "shop"), SchemaObject(kind: .view, name: "secret", database: "shop"),
    ]

    private func found(for changes: [SchemaChange], statements: [String]? = []) -> SchemaReach {
        let key = ForeignKeyConstraint(
            source: Self.orders, target: Self.users, name: "k", ordinal: 0, pairs: [.init(column: "user_id", referencedColumn: "id")],
            onDelete: .noAction, onUpdate: .noAction, isEnforced: true, isValidated: true
        )
        let rules: [(ref: TableRef, rules: TableRules)] = [
            (Self.orders, TableRules(foreignKeys: [TableRules.ForeignKey(key)])), (Self.users, TableRules()),
            (TableRef(database: "shop", name: "open_orders"), TableRules(viewText: "SELECT o.id, o.total FROM shop.orders o")),
            (TableRef(database: "shop", name: "secret"), TableRules(unknown: ["view_text"])),
        ]
        return SchemaReach(
            of: ChangedName.all(in: changes.map { PlannedStatement(sql: "x", changes: [$0]) }), objects: Self.objects, rules: rules,
            statements: statements, names: TableNames(Self.objects, defaultSchema: "shop"), driver: .postgres
        )
    }

    @Test func aColumnIsFoundWhereItIsNamedBesideItsTable() {
        let dropped = SchemaChange.dropColumn(Self.orders, ColumnSpec(name: "total", type: "int"))
        let reach = found(for: [dropped], statements: [
            "SELECT \"Total\" FROM orders", "SELECT id FROM orders", "SELECT total FROM users", "select total from shop.orders",
            "select total from shop.orders",
        ])
        #expect(reach.views.map(\.name) == ["open_orders"])
        #expect(reach.tables.isEmpty)
        #expect(reach.queries == ["SELECT \"Total\" FROM orders", "select total from shop.orders"])
        #expect(reach.unreadViews == 1)
        #expect(reach.isSchemaRead)
    }

    @Test func aRenamedTableReachesTheKeysThatReferToIt() {
        let reach = found(for: [.renameTable(Self.users, to: "people")], statements: ["SELECT * FROM users"])
        #expect(reach.tables == [Self.orders])
        #expect(reach.queries == ["SELECT * FROM users"])
    }

    /// The removed table is the one that others use, not the one that takes
    /// its name.
    @Test func aRemovedTableIsFoundWhenAnotherTakesItsName() {
        let empty = TableSpec(columns: [])
        let takers: [(change: SchemaChange, before: [TableRef])] = [
            (.renameTable(Self.orders, to: "users"), [Self.users, Self.orders]), (.createTable(Self.users, empty), [Self.users]),
        ]
        for (taker, before) in takers {
            let statements = [SchemaChange.dropTable(Self.users, empty), taker].map { PlannedStatement(sql: "x", changes: [$0]) }
            #expect(SchemaServer.tables(before: statements) == before)
            #expect(ChangedName.all(in: statements) == before.map { ChangedName(table: $0, column: nil) })
            let cost = SchemaServer(driver: .postgres, version: "16").costs(of: statements).first ?? nil
            #expect(cost?.blocked == .everything)
        }
        let reach = found(for: [.dropTable(Self.users, empty), .createTable(Self.users, empty)], statements: ["SELECT * FROM users"])
        #expect(reach.tables == [Self.orders])
        #expect(reach.queries == ["SELECT * FROM users"])
    }

    @Test func aHistoryThatIsOffIsNotAnEmptyOne() {
        #expect(found(for: [.renameTable(Self.users, to: "people")], statements: nil).queries == nil)
        #expect(!SchemaReach().isSchemaRead)
    }

    @Test func newPartsBreakNothing() {
        let added = PlannedStatement(sql: "x", changes: [
            .addColumn(Self.orders, ColumnSpec(name: "a", type: "int")), .createIndex(Self.orders, IndexSpec(name: "i", columns: ["a"])),
        ])
        #expect(ChangedName.all(in: [added]).isEmpty)
    }
}

/// Which functions, procedures and triggers a change can break.
@Suite("Functions, procedures and triggers that a schema change reaches")
struct RoutineReachTests {
    private static let orders = TableRef(database: "shop", name: "orders")
    private static let renamed = SchemaChange.renameTable(orders, to: "sales")
    private static let dropped = SchemaChange.dropColumn(orders, ColumnSpec(name: "total", type: "int"))

    private static func id(_ name: String, _ kind: RoutineID.Kind = .function, on table: TableRef? = nil) -> RoutineID {
        RoutineID(kind: kind, name: name, database: "shop", table: table)
    }

    private static func user(
        _ id: RoutineID, _ basis: RoutineUse.Basis? = .text, column: String? = nil, gaps: [RoutineGap] = [], texts: [String] = [],
        through: [RoutineReach.User.View] = [], allColumns: RoutineUse.AllColumns? = nil
    ) -> RoutineReach.User {
        var uses = basis.map { [RoutineUse(target: .object(orders), column: column, action: .writes, basis: $0)] } ?? []
        // The server has a row of the table beside those of its columns.
        if let allColumns { uses.append(RoutineUse(target: .object(orders), action: .writes, basis: .server, allColumns: allColumns)) }
        return RoutineReach.User(id: id, uses: RoutineUses(uses: uses, gaps: gaps), texts: texts, views: through)
    }

    private func reach(
        of change: SchemaChange, _ users: [RoutineReach.User], canBeMissing: [RoutineID] = [], views: [TableRef] = [],
        dependents: [ColumnDependent] = [], driver: DriverID = .postgres
    ) -> RoutineReach {
        let uses = RemovedColumnUses(table: Self.orders, column: "total", dependents: dependents)
        return RoutineReach(
            of: [PlannedStatement(sql: "x", risks: [.columnUsed(uses)], changes: [change])], users: users, canBeMissing: canBeMissing,
            searched: 12, listGaps: [], views: views, driver: driver
        )
    }

    @Test func aRoutineThatWritesTheTableIsNamed() {
        let told = Self.user(Self.id("close_month"), .server), read = Self.user(Self.id("import"))
        let found = reach(of: Self.renamed, [told, read])
        #expect(found.matches.map(\.id) == [told.id, read.id])
        #expect(found.matches.map(\.basis) == [.server, .text])
        #expect(found.withoutColumn == 0 && found.searched == 12)
    }

    @Test func aRoutineNotReadInFullIsAlwaysCounted() {
        let hidden = Self.id("run_any"), builds = Self.user(Self.id("export"), gaps: [.runTimeStatement])
        for change in [Self.renamed, Self.dropped] {
            let found = reach(of: change, [builds], canBeMissing: [hidden])
            #expect(found.notReadInFull.contains(hidden))
            // One that is named has the mark beside its name.
            #expect(found.matches.contains { $0.id == builds.id && !$0.isReadInFull } != found.notReadInFull.contains(builds.id))
        }
    }

    @Test func aColumnNamedByTheServerIsCertain() {
        let told = Self.user(Self.id("told"), .server, column: "total", texts: ["SELECT total FROM orders"])
        let other = Self.user(Self.id("other"), .server, column: "id", texts: ["SELECT id, total FROM orders JOIN bills"])
        let read = Self.user(Self.id("read"), texts: ["SELECT o.\"Total\" FROM orders o"])
        let without = Self.user(Self.id("without"), texts: ["INSERT INTO orders SELECT * FROM new_orders -- total"])
        let found = reach(of: Self.dropped, [told, other, read, without], driver: .sqlserver)
        #expect(found.matches.map(\.id.name) == ["told", "read"])
        #expect(found.matches.map(\.basis) == [.server, .text])
        // `*` can stand for the column. The server names the columns of
        // `other`, and this is none of them.
        #expect(found.withoutColumn == 1)
        #expect(found.found == 2 && found.notKnown == 1)
        #expect(!told.needsText(for: [ChangedName(table: Self.orders, column: "total")], on: .sqlserver))
        #expect(!other.needsText(for: [ChangedName(table: Self.orders, column: "total")], on: .sqlserver))
        #expect(read.needsText(for: [ChangedName(table: Self.orders, column: "total")], on: .sqlserver))
        #expect(!read.needsText(for: [ChangedName(table: Self.orders, column: nil)], on: .sqlserver))
    }

    /// PostgreSQL has a dependency on `id` alone for this one.
    @Test func aUseOfTheWholeRowOnPostgresStaysOpen() {
        let whole = Self.user(Self.id("export"), .server, column: "id", texts: ["SELECT to_jsonb(o) FROM orders o WHERE o.id = i"])
        let found = reach(of: Self.dropped, [whole])
        #expect(found.matches.isEmpty && found.withoutColumn == 1 && found.notKnown == 1)
        #expect(whole.needsText(for: [ChangedName(table: Self.orders, column: "total")], on: .postgres))
        let named = Self.user(Self.id("sum"), .server, column: "id", texts: ["SELECT o.id, (o).total FROM orders o"])
        #expect(reach(of: Self.dropped, [named]).matches.map(\.basis) == [.text])
    }

    /// Its columns are not known then, and it hides nothing else.
    @Test func aRoutineThatWaitsForItsDetailsHasNoMark() {
        let uses = RoutineUses(uses: [RoutineUse(target: .object(Self.orders), action: .writes, basis: .text)], gaps: [.notReadYet])
        let found = reach(of: Self.dropped, [RoutineReach.User(id: Self.id("import"), uses: uses, isReadInFull: true)], driver: .sqlserver)
        #expect(found.notReadInFull.isEmpty && found.withoutColumn == 1)
    }

    /// `SELECT *` breaks with any column, also beside columns that are named.
    @Test func aUseOfAllColumnsIsAUseOfEachColumn() {
        let all = Self.user(Self.id("all"), .server, column: "id", allColumns: .used)
        let found = reach(of: Self.dropped, [all], driver: .sqlserver)
        #expect(found.matches.map(\.basis) == [.server] && found.withoutColumn == 0)
        // An older server does not say it of an INSERT.
        let unknown = Self.user(Self.id("unknown"), .server, column: "id", allColumns: .notKnown)
        let open = reach(of: Self.dropped, [unknown], driver: .sqlserver)
        #expect(open.matches.isEmpty && open.withoutColumn == 1)
    }

    /// A column that the server names is no word about one that it could not
    /// resolve.
    @Test func columnsThatWereNotResolvedStayUnknown() {
        let part = Self.user(Self.id("part"), .server, column: "id", gaps: [.columnsNotResolved])
        let found = reach(of: Self.dropped, [part], driver: .sqlserver)
        #expect(found.matches.isEmpty && found.withoutColumn == 0 && found.notReadInFull == [part.id])
    }

    /// SQL Server can give a name as the text has it, which by the collation
    /// can be that of another column. PostgreSQL can have both in one table.
    @Test func aColumnNamedInAnotherCaseIsNotCertain() {
        let told = Self.user(Self.id("told"), .server, column: "Total"), exact = Self.user(Self.id("exact"), .server, column: "total")
        #expect(reach(of: Self.dropped, [told, exact], driver: .sqlserver).matches.map(\.basis) == [.text, .server])
        #expect(reach(of: Self.dropped, [told, exact]).matches.map(\.id) == [exact.id])
    }

    /// They go with the table, so none of them breaks.
    @Test func theTriggersOfARemovedTableGoWithIt() {
        let trigger = Self.user(Self.id("log_total", .trigger, on: Self.orders), nil), other = Self.user(Self.id("import"))
        let found = reach(of: .dropTable(Self.orders, TableSpec(columns: [])), [trigger, other])
        #expect(found.removed.map(\.id) == [trigger.id] && found.matches.map(\.id) == [other.id])
        #expect(found.found == 2)
        #expect(reach(of: Self.renamed, [trigger]).removed.isEmpty)
    }

    @Test func aTriggerThatIsTurnedOffIsMarked() {
        let trigger = RoutineReach.User(
            id: Self.id("log_total", .trigger, on: Self.orders), uses: RoutineUses(uses: [], gaps: []), isDisabled: true
        )
        #expect(reach(of: Self.renamed, [trigger]).matches.map(\.isDisabled) == [true])
    }

    /// PostgreSQL keeps a body as a string, and a statement can stand in one
    /// inside it.
    @Test func aColumnIsFoundInABodyThatIsAString() {
        let bodies = [
            "CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $$ SELECT sum(total) FROM orders $$",
            "CREATE FUNCTION f() RETURNS int LANGUAGE sql AS 'SELECT sum(total) FROM orders'",
            "CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS $f$ BEGIN EXECUTE 'UPDATE orders SET total = 0'; END $f$",
        ]
        for body in bodies { #expect(reach(of: Self.dropped, [Self.user(Self.id("f"), texts: [body])]).matches.count == 1, "\(body)") }
        let other = "CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $$ SELECT subtotal FROM orders /* total */ $$"
        #expect(reach(of: Self.dropped, [Self.user(Self.id("f"), texts: [other])]).matches.isEmpty)
    }

    /// A trigger names its table nowhere, and on PostgreSQL its function reads
    /// the column of the changed row.
    @Test func aTriggerOfTheTableIsFoundByWhatItRuns() {
        let trigger = Self.id("log_total", .trigger, on: Self.orders)
        let reads = Self.user(trigger, nil, texts: [
            "CREATE TRIGGER log_total AFTER UPDATE ON shop.orders FOR EACH ROW EXECUTE FUNCTION log()",
            "CREATE FUNCTION log() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM note(NEW.total); RETURN NEW; END $$",
        ])
        #expect(reach(of: Self.dropped, [reads]).matches == [.init(id: trigger, basis: .text, isReadInFull: true)])
        #expect(reach(of: Self.renamed, [reads]).matches.map(\.basis) == [.server])
        #expect(reach(of: Self.dropped, [Self.user(trigger, nil)]).withoutColumn == 1)
        let calls = RoutineUses(uses: [RoutineUse(target: .routine(Self.id("log()")), action: .calls, basis: .server)], gaps: [])
        #expect(RoutineReach.User(id: trigger, uses: calls).sources(on: .postgres) == [trigger, Self.id("log()")])
        #expect(RoutineReach.User(id: Self.id("p"), uses: calls).sources(on: .postgres) == [Self.id("p")])
        // A procedure that a trigger calls elsewhere has no changed row, and
        // is found by its own text.
        #expect(RoutineReach.User(id: trigger, uses: calls).sources(on: .sqlserver) == [trigger])
    }

    @Test func aViewLeadsToARoutineOnlyWhenItNamesTheColumn() {
        let view = TableRef(database: "shop", name: "open_orders")
        let mail = Self.user(Self.id("mail"), nil, through: [.init(view: view, table: Self.orders)])
        #expect(reach(of: Self.renamed, [mail]).matches.map(\.basis) == [.view])
        #expect(reach(of: Self.dropped, [mail], views: [view]).matches.map(\.id) == [mail.id])
        let unknown = reach(of: Self.dropped, [mail])
        #expect(unknown.matches.isEmpty && unknown.withoutColumn == 1)
    }

    /// The warnings above name what the server said of a removed column.
    @Test func whatIsNamedAboveIsNotNamedAgain() {
        let told = Self.user(Self.id("told"), texts: ["SELECT total FROM orders"]), read = Self.user(Self.id("read"), texts: ["SELECT total"])
        var dependent = ColumnDependent(column: "total", kind: .other, name: "function told()", outcome: .refused)
        dependent.routine = told.id
        let found = reach(of: Self.dropped, [told, read], canBeMissing: [], dependents: [dependent])
        #expect(found.namedAbove == [told.id] && found.matches.map(\.id) == [read.id] && found.notReadInFull.isEmpty)
        #expect(found.found == 2 && found.notKnown == 0 && found.isNamedAboveCertain)
        // Of a partition only some are named there.
        dependent.table = "shop.orders_2026"
        let inPartition = reach(of: Self.dropped, [told], dependents: [dependent])
        #expect(inPartition.namedAbove.isEmpty && inPartition.matches.map(\.id) == [told.id])
    }

    /// It can use another changed name, which the warnings do not say.
    @Test func oneNamedAboveKeepsWhatElseIsKnownOfIt() {
        let note = SchemaChange.dropColumn(Self.orders, ColumnSpec(name: "note", type: "text"))
        var dependent = ColumnDependent(column: "total", kind: .other, name: "function told()", outcome: .refused)
        dependent.routine = Self.id("told")
        func found(_ user: RoutineReach.User, canBeMissing: [RoutineID] = []) -> RoutineReach {
            let uses = RemovedColumnUses(table: Self.orders, column: "total", dependents: [dependent])
            return RoutineReach(
                of: [PlannedStatement(sql: "x", risks: [.columnUsed(uses)], changes: [Self.dropped, note])], users: [user],
                canBeMissing: canBeMissing, searched: 1, listGaps: [], views: [], driver: .postgres
            )
        }
        let both = found(Self.user(Self.id("told"), texts: ["SELECT total, note FROM orders"]))
        #expect(both.namedAbove == [Self.id("told")] && both.matches.map(\.id) == [Self.id("told")] && both.found == 1)
        let part = found(Self.user(Self.id("told"), gaps: [.runTimeStatement], texts: ["SELECT total FROM orders"]))
        #expect(part.matches.isEmpty && part.notReadInFull == [Self.id("told")])
        // It is counted among those that are known already.
        #expect(part.found == 1 && part.notKnown == 0)
        // Its text is not kept, so it can use `note`.
        let open = found(Self.user(Self.id("told")))
        #expect(open.matches.isEmpty && open.withoutColumn == 1 && open.found == 1 && open.notKnown == 0)
        let unlisted = found(Self.user(Self.id("other"), texts: ["SELECT 1"]), canBeMissing: [Self.id("told")])
        #expect(unlisted.notReadInFull == [Self.id("told")])
    }

    /// SQLite tells no dependents, so its warnings come from the text.
    @Test func aWarningFromATextIsNotTheWordOfTheServer() {
        for isCertain in [true, false] {
            var dependent = ColumnDependent(column: "total", kind: .other, name: "trigger t", outcome: .refused, isCertain: isCertain)
            dependent.routine = Self.id("told")
            #expect(reach(of: Self.dropped, [], dependents: [dependent]).isNamedAboveCertain == isCertain)
        }
    }

    /// One that two changed tables have in common stands once, with the surer
    /// of its two reasons.
    @Test func aRoutineIsListedOnce() {
        let users = [Self.user(Self.id("both")), Self.user(Self.id("both"), .server)]
        #expect(reach(of: Self.renamed, users).matches.map(\.basis) == [.server])
    }
}
