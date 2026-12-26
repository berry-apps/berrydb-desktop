import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// What a plan can say beyond what the table designer shows: whole indexes,
/// named keys, checks, options, and the place of a column.
@Suite("Schema wording")
struct SchemaWordingTests {
    private static let ref = TableRef(database: "app", name: "orders")

    private func sqls(_ original: TableDesign, _ edited: TableDesign, _ driver: DriverID) throws -> [String] {
        try TableAlteration(original: original, edited: edited, driver: driver).statements(dialect: driver.testDialect)
    }

    private func design(_ columns: [ColumnDesign]) -> TableDesign {
        var design = TableDesign(name: "orders", database: "app", columns: columns)
        design.keys = KeyFacts()
        design.checks = []
        return design
    }

    private func column(_ name: String, _ type: String) -> ColumnDesign {
        var column = ColumnDesign(name: name, type: type)
        column.definition = ColumnDefinition(name: name, type: type, isNullable: true)
        return column
    }

    @Test func aNewTableHasItsKeysChecksAndOptions() throws {
        var table = TableDesign(name: "orders", database: "app", columns: [ColumnDesign(name: "id", type: "int", isNullable: false, isPrimaryKey: true)])
        var key = KeySpec(name: "orders_pk", columns: ["id"], isPrimary: true)
        key.wording = "PRIMARY KEY (id) DEFERRABLE"
        table.keys = KeyFacts(primaryKey: key)
        table.checks = [CheckDesign(name: "positive", condition: "id > 0")]
        table.options = TableOptions(kind: "UNLOGGED")
        var index = IndexDesign(name: "by_id", columns: ["id"])
        index.wording = IndexWording(definition: "USING brin (id)")
        table.indexes = [index]
        let alteration = TableAlteration(original: SchemaDesign(tables: []), edited: SchemaDesign(tables: [table]), driver: .postgres)
        let sqls = try alteration.statements(dialect: DriverID.postgres.testDialect)
        #expect(sqls == [
            """
            CREATE UNLOGGED TABLE "app"."orders" (
              "id" int NOT NULL,
              CONSTRAINT "orders_pk" PRIMARY KEY (id) DEFERRABLE,
              CONSTRAINT "positive" CHECK (id > 0)
            )
            """,
            #"CREATE INDEX "by_id" ON "app"."orders" USING brin (id)"#,
        ])
    }

    @Test func anIndexWithAnotherWordingIsMadeAgain() throws {
        var original = design([column("total", "integer")])
        original.indexes = [IndexDesign(name: "by_total", columns: ["total"])]
        var edited = original
        edited.indexes[0].wording = IndexWording(definition: #"("total") WHERE total > 0"#)
        #expect(try sqls(original, edited, .postgres) == [
            #"DROP INDEX "app"."by_total""#, #"CREATE INDEX "by_total" ON "app"."orders" ("total") WHERE total > 0"#,
        ])
    }

    @Test func anotherCollationIsAChangeOfTheColumn() throws {
        let original = design([column("code", "text")])
        var edited = original
        edited.columns[0].definition?.collation = #""C""#
        #expect(try sqls(original, edited, .postgres).first?.hasSuffix(#"TYPE text COLLATE "C""#) == true)
        #expect(try sqls(original, original, .postgres).isEmpty)
    }

    @Test func aPrimaryKeyWithAnotherNameIsRenamed() throws {
        var original = design([ColumnDesign(name: "id", type: "int", isNullable: false, isPrimaryKey: true)])
        original.keys = KeyFacts(primaryKey: KeySpec(name: "old_pk", columns: ["id"], isPrimary: true))
        var edited = original
        edited.keys?.primaryKey?.name = "new_pk"
        #expect(try sqls(original, edited, .postgres) == [#"ALTER TABLE "app"."orders" RENAME CONSTRAINT "old_pk" TO "new_pk""#])
    }

    @Test func aNewColumnTakesItsPlaceOnMySQL() throws {
        let original = design([column("id", "int")])
        var edited = original
        var new = ColumnDesign(name: "code", type: "int")
        new.placement = "FIRST"
        edited.columns.append(new)
        #expect(try sqls(original, edited, .mysql) == ["ALTER TABLE `app`.`orders` ADD COLUMN `code` int FIRST"])
    }

    @Test func aNamedDefaultOfANewColumnCanBeTakenOffAgain() throws {
        let original = design([column("id", "int")])
        var edited = original
        var new = ColumnDesign(name: "code", type: "int", defaultValue: "0")
        new.definition = ColumnDefinition(name: "code", type: "int", isNullable: true, defaultValue: "0")
        new.definition?.defaultConstraint = "DF_orders_code"
        edited.columns.append(new)
        let plan = TableAlteration(original: original, edited: edited, driver: .sqlserver).plan
        let emitter = try #require(DriverID.sqlserver.schemaChangeEmitter)
        let dialect = DriverID.sqlserver.testDialect
        #expect(try emitter.statements(for: plan, dialect: dialect).map(\.sql) == [
            "ALTER TABLE [app].[orders] ADD [code] int CONSTRAINT [DF_orders_code] DEFAULT 0",
        ])
        let back = SchemaChangePlan(changes: plan.changes.map(\.inverse))
        #expect(try emitter.statements(for: back, dialect: dialect).map(\.sql) == [
            "ALTER TABLE [app].[orders] DROP CONSTRAINT [DF_orders_code]", "ALTER TABLE [app].[orders] DROP COLUMN [code]",
        ])
    }

    @Test func aKeyThatWentFirstIsNotPartOfTheRemovedTable() throws {
        func table(_ name: String, to other: String) -> TableDesign {
            var key = ForeignKeyDesign(column: "other", referencedTable: other, referencedColumn: "id")
            key.constraintName = "\(name)_key"
            return TableDesign(name: name, database: "app", columns: [column("id", "int"), column("other", "int")], foreignKeys: [key])
        }
        let tables = [table("a", to: "b"), table("b", to: "a")]
        let edited = SchemaDesign(tables: [], dropped: Set(tables.map(\.id)))
        let plan = TableAlteration(original: SchemaDesign(tables: tables), edited: edited, driver: .postgres).plan
        let back = SchemaChangePlan(changes: plan.changes.reversed().map(\.inverse))
        let sqls = try #require(DriverID.postgres.schemaChangeEmitter).statements(for: back, dialect: DriverID.postgres.testDialect).map(\.sql)
        #expect(sqls.count == 3 && sqls.joined().components(separatedBy: "FOREIGN KEY").count == 3, "\(sqls)")
    }
}
