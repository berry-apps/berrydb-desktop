import BerryDriverKit
import Testing

@testable import BerryCore

/// What is said about a foreign key before it is planned.
@Suite("Foreign key check")
struct ForeignKeyCheckTests {
    private static let engines: [DriverID] = [.postgres, .mysql, .sqlite, .sqlserver]

    private func table(_ name: String, _ columns: [(name: String, type: String)]) -> TableDesign {
        TableDesign(name: name, columns: columns.map { column in
            ColumnDesign(name: column.name, type: column.type, isNullable: column.name != "id", isPrimaryKey: column.name == "id")
        })
    }

    private func foreignKey(_ column: String, to referenced: String = "id") -> ForeignKeyDesign {
        ForeignKeyDesign(column: column, referencedTable: "parent", referencedColumn: referenced)
    }

    @Test(arguments: engines)
    func aKeyToThePrimaryKeyIsFine(driver: DriverID) {
        let child = table("child", [("id", "int"), ("parent_id", "int")])
        let parent = table("parent", [("id", "int")])
        #expect(foreignKey("parent_id").problems(in: child, referencing: parent, driver: driver).isEmpty)
    }

    @Test func whatIsMissingIsNamed() {
        let child = table("child", [("id", "int")]), parent = table("parent", [("id", "int")])
        #expect(foreignKey("").problems(in: child, referencing: parent, driver: .postgres) == [.incomplete])
        #expect(foreignKey("gone").problems(in: child, referencing: parent, driver: .postgres) == [.columnMissing("gone")])
        #expect(foreignKey("id", to: "gone").problems(in: child, referencing: parent, driver: .postgres) == [.referencedColumnMissing("gone")])
    }

    @Test(arguments: engines)
    func aColumnThatIsNotUniqueIsRefused(driver: DriverID) {
        let child = table("child", [("id", "int"), ("code", "int")])
        var parent = table("parent", [("id", "int"), ("code", "int")])
        let key = foreignKey("code", to: "code")
        #expect(key.problems(in: child, referencing: parent, driver: driver) == [.targetNotUnique(["code"])])
        parent.indexes = [IndexDesign(name: "parent_code", columns: ["code"], isUnique: true)]
        #expect(key.problems(in: child, referencing: parent, driver: driver).isEmpty)
        // A filter or an expression can make it less than unique.
        parent.indexes[0].extras = nil
        #expect(key.problems(in: child, referencing: parent, driver: driver).isEmpty)
    }

    @Test func typesAreComparedByTheRulesOfTheEngine() {
        func isFine(_ type: String, _ other: String, _ driver: DriverID) -> Bool {
            let child = table("child", [("id", "int"), ("parent_id", type)])
            return foreignKey("parent_id").problems(in: child, referencing: table("parent", [("id", other)]), driver: driver).isEmpty
        }
        #expect(isFine("integer", "bigint", .postgres))
        #expect(!isFine("text", "bigint", .postgres))
        #expect(!isFine("int", "bigint", .mysql))
        #expect(!isFine("int", "int unsigned", .mysql))
        #expect(isFine("varchar(20)", "varchar(40)", .mysql))
        #expect(!isFine("int", "bigint", .sqlserver))
        // A type that somebody defined is left to the server.
        #expect(isFine("mood", "text", .postgres))
        // SQLite compares whatever there is.
        #expect(isFine("TEXT", "INTEGER", .sqlite))
    }

    @Test func aRequiredColumnCannotBeEmptied() {
        var child = table("child", [("id", "int"), ("parent_id", "int")])
        child.columns[1].isNullable = false
        let parent = table("parent", [("id", "int")])
        var key = foreignKey("parent_id")
        key.onDelete = .setNull
        #expect(key.problems(in: child, referencing: parent, driver: .mysql) == [.emptiesRequiredColumn("parent_id")])
        #expect(key.problems(in: child, referencing: parent, driver: .postgres).isEmpty)
        child.columns[1].isNullable = true
        #expect(key.problems(in: child, referencing: parent, driver: .mysql).isEmpty)
    }
}

/// New keys and indexes follow the name of what they were pointed at.
@Suite("Renaming in a design")
struct DesignRenameTests {
    private let customers = TableDesign(name: "customers", columns: [ColumnDesign(name: "id", type: "int", isPrimaryKey: true)])
    private let orders = TableDesign(name: "orders", columns: [ColumnDesign(name: "customer_id", type: "int")])

    @Test func aNewKeyFollowsTheTableAndTheColumn() {
        let original = SchemaDesign(tables: [customers, orders])
        var edited = original
        edited.tables[1].foreignKeys = [ForeignKeyDesign(column: "customer_id", referencedTable: "customers", referencedColumn: "id")]
        edited = edited.renaming(table: customers.id, to: "clients", from: original)
        edited = edited.renaming(column: customers.columns[0].id, of: customers.id, to: "number", from: original)
        edited = edited.renaming(column: orders.columns[0].id, of: orders.id, to: "client", from: original)
        let key = edited.tables[1].foreignKeys[0]
        #expect(key.referencedTable == "clients")
        #expect(key.pairs == [.init(column: "client", referencedColumn: "number")])
        #expect(edited.tables[0].name == "clients" && edited.tables[0].columns[0].name == "number")
    }

    /// The plan reads the names of a key that nobody edited as those from
    /// before.
    @Test func aKeyThatWasReadKeepsItsNames() {
        var orders = orders
        orders.foreignKeys = [ForeignKeyDesign(column: "customer_id", referencedTable: "customers", referencedColumn: "id")]
        let original = SchemaDesign(tables: [customers, orders])
        let edited = original.renaming(table: customers.id, to: "clients", from: original)
        #expect(edited.tables[1] == orders)
        let plan = DesignEditDiff.plan(original: original, edited: edited, driver: .postgres)
        #expect(plan.blocked.isEmpty)
        #expect(plan.changes == [.renameTable(customers.plainRef, to: "clients")])
    }

    @Test func aNewIndexFollowsItsColumn() {
        let original = SchemaDesign(tables: [orders])
        var edited = original
        edited.tables[0].indexes = [IndexDesign(name: "i", columns: ["customer_id"])]
        edited = edited.renaming(column: orders.columns[0].id, of: orders.id, to: "client", from: original)
        #expect(edited.tables[0].indexes[0].columns == ["client"])
    }
}
