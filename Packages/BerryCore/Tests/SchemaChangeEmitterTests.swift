import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import Testing

@testable import BerryCore

/// The statements of a new table on each engine. `TableAlterationTests`
/// covers the changes to an existing one.
@Suite("Schema change emitter")
struct SchemaChangeEmitterTests {
    private static let table = TableRef(database: "sales", name: "orders")
    private static let spec = TableSpec(
        columns: [
            ColumnSpec(name: "id", type: "int", isNullable: false, isPrimaryKey: true),
            ColumnSpec(name: "customer_id", type: "int", defaultValue: "0"),
        ],
        foreignKeys: [ForeignKeySpec(
            column: "customer_id", referencedSchema: "crm", referencedTable: "customers", referencedColumn: "id",
            onDelete: .setNull, onUpdate: .cascade
        )]
    )
    private static let index = IndexSpec(name: "idx_customer", columns: ["customer_id"])

    private func statements(
        _ changes: [SchemaChange], driver: DriverID, dialect: any SQLDialect
    ) throws -> [PlannedStatement] {
        try #require(driver.schemaChangeEmitter).statements(for: SchemaChangePlan(changes: changes), dialect: dialect)
    }

    private func dialect(of driver: DriverID) -> any SQLDialect {
        switch driver {
        case .postgres: PostgresDialect()
        case .mysql: MySQLDialect()
        case .sqlserver: SQLServerDialect()
        default: SQLiteDialect()
        }
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver])
    func createTableEmitsQualifiedNames(driver: DriverID) throws {
        let dialect = dialect(of: driver)
        func name(_ parts: String...) -> String { parts.map(dialect.quoteIdentifier).joined(separator: ".") }

        let planned = try statements(
            [.createTable(Self.table, Self.spec), .createIndex(Self.table, Self.index)], driver: driver, dialect: dialect
        )

        #expect(planned.map(\.sql) == [
            """
            CREATE TABLE \(name("sales", "orders")) (
              \(name("id")) int NOT NULL,
              \(name("customer_id")) int\(driver == .sqlserver ? " NULL" : "") DEFAULT 0,
              PRIMARY KEY (\(name("id"))),
              FOREIGN KEY (\(name("customer_id"))) REFERENCES \(name("crm", "customers")) (\(name("id"))) ON DELETE SET NULL ON UPDATE CASCADE
            )
            """,
            "CREATE INDEX \(name("idx_customer")) ON \(name("sales", "orders")) (\(name("customer_id")))",
        ])
        // Only MySQL keeps the table when the index then fails.
        let risks: Set<ChangeRisk> = driver == .mysql ? [.nonTransactional] : []
        #expect(planned.map(\.risks) == [risks, risks])
    }

    /// SQL Server refuses NULL on a column of the primary key.
    @Test func aPrimaryKeyColumnIsNotDeclaredNullOnSQLServer() throws {
        let spec = TableSpec(columns: [ColumnSpec(name: "id", type: "int", isPrimaryKey: true)])
        #expect(try statements([.createTable(Self.table, spec)], driver: .sqlserver, dialect: SQLServerDialect()).map(\.sql)
            == ["CREATE TABLE [sales].[orders] (\n  [id] int,\n  PRIMARY KEY ([id])\n)"])
    }

    /// A SQLite file has no schemas to name.
    @Test(arguments: [DriverID.sqlite, .libsql])
    func createTableOnSQLiteNamesNoSchema(driver: DriverID) throws {
        var spec = Self.spec
        spec.foreignKeys[0].referencedSchema = nil
        let sql = try statements([.createTable(TableRef(name: "orders"), spec)], driver: driver, dialect: SQLiteDialect())
        #expect(sql.count == 1)
        #expect(sql[0].sql.hasPrefix(#"CREATE TABLE "orders" ("#))
        #expect(sql[0].sql.contains(#"REFERENCES "customers" ("id") ON DELETE SET NULL ON UPDATE CASCADE"#))
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite])
    func dropTableSaysWhatItDeletes(driver: DriverID) throws {
        let dialect = dialect(of: driver)
        #expect(try statements([.dropTable(Self.table, Self.spec)], driver: driver, dialect: dialect) == [PlannedStatement(
            sql: "DROP TABLE \(dialect.qualifiedName(of: Self.table))",
            risks: [.dataLoss(column: "id"), .dataLoss(column: "customer_id")]
        )])
    }

    /// A change of another table may need the new one, so the clauses MySQL
    /// takes in one ALTER TABLE are not moved past a CREATE TABLE.
    @Test func mysqlKeepsTheOrderAroundANewTable() throws {
        let other = TableRef(database: "sales", name: "lines")
        let key = ForeignKeySpec(column: "order_id", referencedTable: "orders", referencedColumn: "id")
        let sqls = try statements([
            .addColumn(other, ColumnSpec(name: "order_id", type: "int")),
            .createTable(Self.table, TableSpec(columns: [ColumnSpec(name: "id", type: "int", isPrimaryKey: true)])),
            .addForeignKey(other, key),
            .createIndex(other, IndexSpec(name: "idx_order", columns: ["order_id"])),
        ], driver: .mysql, dialect: MySQLDialect()).map(\.sql)
        #expect(sqls == [
            "ALTER TABLE `sales`.`lines` ADD COLUMN `order_id` int",
            "CREATE TABLE `sales`.`orders` (\n  `id` int,\n  PRIMARY KEY (`id`)\n)",
            """
            ALTER TABLE `sales`.`lines`
              ADD FOREIGN KEY (`order_id`) REFERENCES `orders` (`id`),
              ADD INDEX `idx_order` (`order_id`)
            """,
        ])
    }
}
