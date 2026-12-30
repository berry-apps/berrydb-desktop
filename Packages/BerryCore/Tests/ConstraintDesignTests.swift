import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import Foundation
import Testing

@testable import BerryCore

/// Changes of the primary key, the unique constraints and the checks of a
/// table that is there already.
@Suite("Keys and checks of a table")
struct ConstraintDesignTests {
    private static let engines: [DriverID] = [.postgres, .mysql, .sqlserver]
    private static let table = TableRef(database: "sales", name: "orders")
    private static let lines = TableRef(database: "sales", name: "lines")

    /// `id` is the primary key, `code` is unique, and one check is on
    /// `total`. The indexes are those the engine lists.
    private func orders(on driver: DriverID) -> TableDesign {
        var design = TableDesign(name: Self.table.name, database: Self.table.database, columns: [
            ColumnDesign(name: "id", type: "int", isNullable: false, isPrimaryKey: true),
            ColumnDesign(name: "code", type: "int"),
            ColumnDesign(name: "total", type: "int"),
        ])
        design.take([
            ColumnDefinition(name: "id", type: "int", isNullable: false),
            ColumnDefinition(name: "code", type: "int", isNullable: true),
            ColumnDefinition(name: "total", type: "int", isNullable: true),
        ])
        var key = IndexDesign(name: driver == .mysql ? "PRIMARY" : "orders_pk", columns: ["id"], isUnique: true)
        var unique = IndexDesign(name: "orders_code", columns: ["code"], isUnique: true)
        let isClustered: Bool? = driver == .sqlserver ? true : nil
        key.constraint = IndexConstraint(kind: .primaryKey, isClustered: isClustered)
        if driver != .mysql {
            unique.constraint = IndexConstraint(kind: .unique, isClustered: driver == .sqlserver ? false : nil)
        }
        design.indexes = [key, unique]
        design.keys = KeyFacts(primaryKey: KeySpec(
            name: driver == .mysql ? nil : "orders_pk", columns: ["id"], isPrimary: true, isClustered: isClustered
        ))
        design.checks = [CheckDesign(name: "orders_total", condition: "(total > 0)")]
        return design
    }

    private func move(_ design: inout TableDesign) {
        design.columns[0].isPrimaryKey = false
        design.columns[1].isPrimaryKey = true
    }

    private func plan(_ original: TableDesign, on driver: DriverID, _ edit: (inout TableDesign) -> Void) -> SchemaChangePlan {
        var edited = original
        edit(&edited)
        return DesignEditDiff.plan(original: original, edited: edited, driver: driver)
    }

    private func sqls(_ original: TableDesign, on driver: DriverID, _ edit: (inout TableDesign) -> Void) throws -> [String] {
        let made = plan(original, on: driver, edit)
        #expect(made.blocked.isEmpty)
        let emitter = try #require(driver.schemaChangeEmitter)
        return try emitter.statements(for: made, dialect: driver.testDialect).map(\.sql)
    }

    /// The reasons `edit` is blocked for. Undoing every one of them has to
    /// leave the table as it was.
    private func reasons(
        _ original: TableDesign, on driver: DriverID, sourceLocation: SourceLocation = #_sourceLocation,
        _ edit: (inout TableDesign) -> Void
    ) -> [BlockedEdit.Reason] {
        var edited = original
        edit(&edited)
        let blocked = DesignEditDiff.plan(original: original, edited: edited, driver: driver).blocked
        for item in blocked { edited = item.reverted(in: edited, original: original) }
        #expect(edited == original, sourceLocation: sourceLocation)
        return blocked.map(\.reason)
    }

    // MARK: The primary key

    /// Dropped before the new one is added, under the name it had. MySQL
    /// does both in one statement, which leaves the old one when it fails.
    @Test func movingThePrimaryKeyDropsThenAdds() throws {
        #expect(try sqls(orders(on: .postgres), on: .postgres, move) == [
            #"ALTER TABLE "sales"."orders" DROP CONSTRAINT "orders_pk""#,
            #"ALTER TABLE "sales"."orders" ALTER COLUMN "code" SET NOT NULL"#,
            #"ALTER TABLE "sales"."orders" ADD CONSTRAINT "orders_pk" PRIMARY KEY ("code")"#,
        ])
        #expect(try sqls(orders(on: .sqlserver), on: .sqlserver, move) == [
            "ALTER TABLE [sales].[orders] DROP CONSTRAINT [orders_pk]",
            "ALTER TABLE [sales].[orders] ALTER COLUMN [code] int NOT NULL",
            "ALTER TABLE [sales].[orders] ADD CONSTRAINT [orders_pk] PRIMARY KEY CLUSTERED ([code])",
        ])
        // MySQL describes a changed column from the server's text, which this
        // design does not have, so the column is NOT NULL from the start.
        var table = orders(on: .mysql)
        table.columns[1].isNullable = false
        #expect(try sqls(table, on: .mysql, move) == [
            "ALTER TABLE `sales`.`orders`\n  DROP PRIMARY KEY,\n  ADD PRIMARY KEY (`code`)",
        ])
    }

    /// MySQL drops the old key after the renames, when another table has the
    /// name that this one had.
    @Test func aKeyIsDroppedFromItsOwnTableWhenNamesMove() throws {
        var (first, second) = (orders(on: .mysql), orders(on: .mysql))
        first.columns[1].isNullable = false
        second.columns[1].isNullable = false
        second.name = "items"
        var (archive, renamed) = (first, second)
        archive.name = "archive"
        renamed.name = "orders"
        move(&archive)
        move(&renamed)
        let made = DesignEditDiff.plan(
            original: SchemaDesign(tables: [first, second]), edited: SchemaDesign(tables: [archive, renamed]), driver: .mysql
        )
        #expect(made.blocked.isEmpty)
        let emitter = try #require(DriverID.mysql.schemaChangeEmitter)
        let planned = try emitter.statements(for: made, dialect: DriverID.mysql.testDialect)
        #expect(planned.map(\.sql) == [
            "ALTER TABLE `sales`.`orders` RENAME TO `sales`.`archive`",
            "ALTER TABLE `sales`.`items`\n  RENAME TO `sales`.`orders`,\n  DROP PRIMARY KEY,\n  ADD PRIMARY KEY (`code`)",
            "ALTER TABLE `sales`.`archive`\n  DROP PRIMARY KEY,\n  ADD PRIMARY KEY (`code`)",
        ])
        let names = NamesBefore(made.changes)
        let losing = made.changes.filter { if case .dropKey = $0 { true } else { false } }
        #expect(losing.map { names.table(of: $0)?.name } == ["orders", "items"])
        #expect(OnlineSchemaChange.mysql.suits(planned, dialect: DriverID.mysql.testDialect))
    }

    @Test(arguments: engines)
    func aLongerKeyKeepsTheOrderItHad(driver: DriverID) {
        var table = orders(on: driver)
        table.columns[1].isNullable = false
        table.columns[1].isPrimaryKey = true
        table.keys?.primaryKey?.columns = ["code", "id"]
        table.indexes[0].columns = ["code", "id"]
        let made = plan(table, on: driver) { design in
            design.columns[0].name = "number"
            design.columns.append(ColumnDesign(name: "part", type: "int", isPrimaryKey: true))
        }
        #expect(made.blocked.isEmpty)
        let added = made.changes.compactMap { if case .addKey(_, let key) = $0 { key.columns } else { nil } }
        #expect(added == [["code", "number", "part"]])
        // The key is a change of its own and not a part of the column.
        #expect(made.changes.contains(.addColumn(Self.table, ColumnSpec(name: "part", type: "int", isNullable: false))))
    }

    @Test(arguments: engines)
    func aTableWithoutAKeyGetsOne(driver: DriverID) {
        var table = orders(on: driver)
        table.columns[0].isPrimaryKey = false
        table.keys = KeyFacts()
        table.indexes.removeFirst()
        let made = plan(table, on: driver) { $0.columns[0].isPrimaryKey = true }
        #expect(made == SchemaChangePlan(changes: [.addKey(Self.table, KeySpec(columns: ["id"], isPrimary: true))]))
    }

    /// The index goes with the key. It is not a second change, and no reason
    /// to hold back the removal of its column.
    @Test(arguments: engines)
    func theIndexOfTheKeyFollowsTheColumns(driver: DriverID) throws {
        let table = orders(on: driver)
        let old = try #require(table.keys?.primaryKey)
        #expect(plan(table, on: driver) { $0.columns[0].isPrimaryKey = false }.changes == [.dropKey(Self.table, old)])
        #expect(plan(table, on: driver) { $0.columns.removeFirst() }.changes
            == [.dropKey(Self.table, old), .dropColumn(Self.table, ColumnSpec(table.columns[0]))])
        #expect(reasons(table, on: driver) { $0.indexes.removeFirst() } == [.primaryKeyChanged])
        #expect(reasons(table, on: driver) { $0.indexes[0].columns = ["code"] } == [.primaryKeyChanged])
        #expect(plan(table, on: driver) { $0.columns[0].name = "number" }.changes
            == [.renameColumn(Self.table, from: "id", to: "number")])
    }

    @Test(arguments: engines)
    func aReferencedKeyIsBlocked(driver: DriverID) {
        var table = orders(on: driver)
        table.keys?.references = [
            KeyFacts.Reference(table: Self.lines, columns: ["id"]),
            KeyFacts.Reference(table: TableRef(database: "crm", name: "notes"), columns: ["code"]),
        ]
        #expect(reasons(table, on: driver) { $0.columns[0].isPrimaryKey = false } == [.keyReferenced(by: ["lines"])])
        #expect(reasons(table, on: driver) { $0.indexes.removeLast() } == [.keyReferenced(by: ["crm.notes"])])
        #expect(reasons(table, on: driver) { $0.indexes[1].columns = ["total"] } == [.keyReferenced(by: ["crm.notes"])])
        table.keys?.references = nil
        #expect(reasons(table, on: driver) { $0.columns[0].isPrimaryKey = false } == [.keyUnread])
        #expect(reasons(table, on: driver) { $0.indexes.removeLast() } == [.keyUnread])
    }

    /// Its own foreign key holds the key too, until the edit removes it.
    @Test(arguments: engines)
    func aTablesOwnKeyCountsWhileItStays(driver: DriverID) {
        var table = orders(on: driver)
        var parent = ForeignKeyDesign(
            column: "total", referencedSchema: "sales", referencedTable: "orders", referencedColumn: "id",
            onDelete: .noAction, onUpdate: .noAction
        )
        parent.constraintName = "orders_parent"
        table.foreignKeys = [parent]
        table.keys?.references = [KeyFacts.Reference(table: Self.table, columns: ["id"])]
        #expect(reasons(table, on: driver) { $0.columns[0].isPrimaryKey = false } == [.keyReferenced(by: ["orders"])])
        let both = plan(table, on: driver) { design in
            design.columns[0].isPrimaryKey = false
            design.foreignKeys = []
        }
        #expect(both.blocked.isEmpty)
    }

    /// Made again, the key would no longer be deferrable. Removing it asks
    /// for nothing of the kind.
    @Test(arguments: engines)
    func aKeyWithMoreThanItsColumnsIsNotMadeAgain(driver: DriverID) {
        var table = orders(on: driver)
        table.columns[1].isNullable = false
        table.keys?.primaryKeyExtras = ["DEFERRABLE"]
        #expect(reasons(table, on: driver) { $0.columns[1].isPrimaryKey = true } == [.keyHas(["DEFERRABLE"])])
        #expect(plan(table, on: driver) { $0.columns[0].isPrimaryKey = false }.blocked.isEmpty)
        table.keys?.primaryKeyExtras = nil
        #expect(reasons(table, on: driver) { $0.columns[1].isPrimaryKey = true } == [.keyUnread])
    }

    @Test func aNumberedColumnKeepsAnIndexOnMySQL() throws {
        let sql = "CREATE TABLE `orders` (\n  `id` int NOT NULL AUTO_INCREMENT,\n  PRIMARY KEY (`id`)\n)"
        let text = try #require(CreateTableText(sql, quotesNames: true))
        var table = orders(on: .mysql)
        table.columns[1].isNullable = false
        table.columns[0].definition?.text = text.columns.first
        #expect(reasons(table, on: .mysql, move) == [.numbersRows("id")])
        #expect(plan(table, on: .mysql) { $0.columns[1].isPrimaryKey = true }.blocked.isEmpty)
        let withIndex = plan(table, on: .mysql) { design in
            move(&design)
            design.indexes.append(IndexDesign(name: "orders_id", columns: ["id"]))
        }
        #expect(withIndex.blocked.isEmpty)
    }

    // MARK: Unique constraints

    /// DROP INDEX refuses the index of a constraint on both engines.
    @Test(arguments: [DriverID.postgres, .sqlserver])
    func aConstraintsIndexIsDroppedAsAConstraint(driver: DriverID) throws {
        let table = orders(on: driver)
        let dialect = driver.testDialect
        let alter = "ALTER TABLE \(dialect.qualifiedName(of: Self.table))"
        let name = dialect.quoteIdentifier("orders_code")
        let total = dialect.quoteIdentifier("total")
        let form = driver == .sqlserver ? " NONCLUSTERED" : ""
        #expect(try sqls(table, on: driver) { $0.indexes.removeLast() } == ["\(alter) DROP CONSTRAINT \(name)"])
        #expect(try sqls(table, on: driver) { $0.indexes[1].columns = ["total"] }
            == ["\(alter) DROP CONSTRAINT \(name)", "\(alter) ADD CONSTRAINT \(name) UNIQUE\(form) (\(total))"])
        #expect(plan(table, on: driver) { $0.indexes[1].name = "orders_sku" }.changes
            == [.renameConstraint(Self.table, from: "orders_code", to: "orders_sku")])
        let old = KeySpec(name: "orders_code", columns: ["code"], isClustered: driver == .sqlserver ? false : nil)
        #expect(plan(table, on: driver) { $0.indexes[1].constraint = nil }.changes == [
            .dropKey(Self.table, old), .createIndex(Self.table, IndexSpec(name: "orders_code", columns: ["code"], isUnique: true)),
        ])
    }

    @Test func renamesNameTheConstraint() throws {
        func rename(_ design: inout TableDesign) {
            design.indexes[1].name = "orders_sku"
            design.checks?[0].name = "it's.total"
        }
        #expect(try sqls(orders(on: .postgres), on: .postgres, rename) == [
            #"ALTER TABLE "sales"."orders" RENAME CONSTRAINT "orders_code" TO "orders_sku""#,
            #"ALTER TABLE "sales"."orders" RENAME CONSTRAINT "orders_total" TO "it's.total""#,
        ])
        #expect(try sqls(orders(on: .sqlserver), on: .sqlserver, rename) == [
            "EXEC sp_rename N'[sales].[orders_code]', N'orders_sku', N'OBJECT'",
            "EXEC sp_rename N'[sales].[orders_total]', N'it''s.total', N'OBJECT'",
        ])
    }

    @Test func anExclusionConstraintStays() {
        var table = orders(on: .postgres)
        table.indexes[1].isUnique = false
        table.indexes[1].constraint = IndexConstraint(kind: .exclusion)
        #expect(reasons(table, on: .postgres) { $0.indexes.removeLast() } == [.exclusionConstraint])
    }

    // MARK: Checks

    @Test(arguments: engines)
    func checksAreAddedChangedAndRemoved(driver: DriverID) {
        let table = orders(on: driver)
        let old = CheckSpec(name: "orders_total", condition: "(total > 0)")
        #expect(plan(table, on: driver) { _ in } == SchemaChangePlan())
        #expect(plan(table, on: driver) { $0.checks?.append(CheckDesign(name: "c", condition: " code > 1 ")) }.changes
            == [.addCheck(Self.table, CheckSpec(name: "c", condition: "code > 1"))])
        #expect(plan(table, on: driver) { $0.checks?.append(CheckDesign(condition: "code > 1")) }.changes
            == [.addCheck(Self.table, CheckSpec(condition: "code > 1"))])
        #expect(plan(table, on: driver) { $0.checks?[0].condition = "total > 5" }.changes
            == [.dropCheck(Self.table, old), .addCheck(Self.table, CheckSpec(name: "orders_total", condition: "total > 5"))])
        #expect(plan(table, on: driver) { $0.checks = [] }.changes == [.dropCheck(Self.table, old)])
    }

    /// The table is never without the check on MySQL, whose statements are
    /// not undone.
    @Test func mysqlReplacesACheckInOneStatement() throws {
        #expect(try sqls(orders(on: .mysql), on: .mysql) { $0.checks?[0].condition = "total > 5" } == [
            "ALTER TABLE `sales`.`orders`\n  DROP CONSTRAINT `orders_total`,\n  ADD CONSTRAINT `orders_total` CHECK (total > 5)",
        ])
    }

    @Test(arguments: engines)
    func aCheckThatCannotBeMadeAgainIsKept(driver: DriverID) {
        var table = orders(on: driver)
        table.checks?[0].extras = ["NOCHECK CONSTRAINT"]
        #expect(reasons(table, on: driver) { $0.checks?[0].condition = "total > 5" } == [.checkHas(["NOCHECK CONSTRAINT"])])
        #expect(plan(table, on: driver) { $0.checks = [] }.blocked.isEmpty)
        table.checks?[0].extras = []
        table.checks?[0].obstacle = "sql_mode = ORACLE"
        #expect(reasons(table, on: driver) { $0.checks?[0].condition = "total > 5" } == [.checkHas(["sql_mode = ORACLE"])])
        #expect(plan(table, on: driver) { $0.checks = [] }.blocked.isEmpty)
        #expect(!table.hasSameDefinition(as: orders(on: driver)))
        table.checks?[0].ownColumn = "total"
        #expect(reasons(table, on: driver) { $0.checks = [] } == [.checkOfColumn])
        table.checks?[0].ownColumn = nil
        table.checks?[0].isRead = false
        #expect(reasons(table, on: driver) { $0.checks = [] } == [.checkUnread])
    }

    /// Each would end the parentheses of CHECK or the statement.
    @Test(arguments: ["", " ", "a > 0) DROP (", "(a > 0", "a > 0; DROP TABLE t", "a > 0 -- note", "a > 0 /* note */"])
    func aConditionIsOneExpression(condition: String) {
        let table = orders(on: .postgres)
        #expect(reasons(table, on: .postgres) { $0.checks?.append(CheckDesign(name: "c", condition: condition)) } == [.incomplete])
        #expect(reasons(table, on: .postgres) { $0.checks?[0].condition = condition } == [.incomplete])
    }

    @Test func aTextMayHoldWhatWouldEndTheCondition() {
        #expect(CheckDesign(condition: "a <> ');--'").isOneCondition(on: .postgres))
        #expect(CheckDesign(condition: #"a <> '\');'"#).isOneCondition(on: .mysql))
        #expect(!CheckDesign(condition: #"a <> '\');'"#).isOneCondition(on: .postgres))
    }

    /// On PostgreSQL brackets hold the elements of an array, and what is in
    /// their strings ends neither the array nor the condition.
    @Test func anArrayOfPostgreSQLIsReadElementByElement() {
        for condition in [
            "(mood = ANY (ARRAY[':]'::text, ':)))'::text]))", "(tag <> ALL (ARRAY['a]'::text, 'b'::text]))",
            "(pair <> ARRAY[ARRAY['a'::text], ARRAY['b'::text]])",
        ] {
            #expect(CheckDesign(condition: condition).isOneCondition(on: .postgres), "\(condition)")
        }
        #expect(!CheckDesign(condition: "(tag = ARRAY['a]'::text])) OR (true").isOneCondition(on: .postgres))
        #expect(CheckDesign(condition: "[a)b] > 0").isOneCondition(on: .sqlserver))
        #expect(CheckDesign(condition: "[a)b] > 0").isOneCondition(on: .sqlite))
    }

    /// What goes with a removed column is named, but for what the plan
    /// removes itself.
    @Test func aCheckOrKeyThatIsRemovedIsNotNamedAgain() {
        var table = orders(on: .postgres)
        table.dependents = [
            ColumnDependent(column: "id", kind: .uniqueIndex, name: "orders_pk", outcome: .removed),
            ColumnDependent(column: "total", kind: .constraint, name: "orders_total", outcome: .removed),
        ]
        #expect(plan(table, on: .postgres) { $0.columns.removeFirst() }.columnUses.isEmpty)
        #expect(plan(table, on: .postgres) { $0.columns.removeLast() }.columnUses.flatMap { $0.dependents ?? [] }.map(\.name)
            == ["orders_total"])
        let both = plan(table, on: .postgres) { design in
            design.columns.removeLast()
            design.checks = []
        }
        #expect(both.columnUses.isEmpty)
    }

    // MARK: What it costs and needs

    @Test func theCostOfAKeyIsThatOfItsRows() throws {
        func costs(_ driver: DriverID, _ version: String) throws -> [StatementCost?] {
            var table = orders(on: driver)
            table.columns[1].isNullable = false
            let emitter = try #require(driver.schemaChangeEmitter)
            let statements = try emitter.statements(for: plan(table, on: driver, move), dialect: driver.testDialect)
            return SchemaServer(driver: driver, version: version).costs(of: statements, storage: [Self.table: "InnoDB"])
        }
        let locksAll = StatementCost(blocked: .everything, work: nil)
        #expect(try costs(.mysql, "8.4.13") == [StatementCost(blocked: .nothing, work: .writesRows)])
        #expect(try costs(.mysql, "11.8.2-MariaDB") == [.unknown])
        #expect(try costs(.postgres, "16.4")
            == [StatementCost(blocked: .everything, work: .definition), StatementCost(blocked: .everything, work: .readsRows)])
        #expect(try costs(.sqlserver, "16.0.4135.4") == [locksAll, locksAll])
    }

    @Test func rowsThatBreakAKeyOrACheckAreAskedFor() {
        func queries(_ changes: [SchemaChange]) -> [String?] {
            let server = SchemaServer(driver: .postgres, version: "16.4")
            let asked = server.requirements(of: [PlannedStatement(sql: "x", changes: changes)], dialect: PostgresDialect())
            return asked.flatMap { $0 }.map { $0.queries?.first }
        }
        let table = TableRef(name: "orders")
        let check = SchemaChange.addCheck(table, CheckSpec(name: "c", condition: "total > 0"))
        #expect(queries([.addKey(table, KeySpec(columns: ["code"], isPrimary: true)), check]) == [
            #"SELECT 1 FROM "orders" WHERE "code" IS NOT NULL GROUP BY "code" HAVING COUNT(*) > 1 LIMIT 1"#,
            #"SELECT 1 FROM "orders" WHERE NOT (total > 0) LIMIT 1"#,
        ])
        // The condition may name the column that is not there yet.
        #expect(queries([.addColumn(table, ColumnSpec(name: "total", type: "int")), check]) == [nil])
    }
}
