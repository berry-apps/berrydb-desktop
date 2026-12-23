import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Table designer DDL")
struct TableDesignTests {
    private let dialect = TestSQLDialect()

    @Test func createTableWithColumnsPKAndDefault() throws {
        let design = TableDesign(
            name: "users",
            columns: [
                ColumnDesign(name: "id", type: "INTEGER", isNullable: false, isPrimaryKey: true),
                ColumnDesign(name: "name", type: "TEXT", isNullable: false),
                ColumnDesign(name: "score", type: "REAL", isNullable: true, defaultValue: "0"),
            ]
        )
        let sql = try design.statements(driver: .sqlite, dialect: dialect)
        #expect(sql.count == 1)
        #expect(sql[0].contains(#"CREATE TABLE "users" ("#))
        #expect(sql[0].contains(#""id" INTEGER NOT NULL"#))
        #expect(sql[0].contains(#""score" REAL DEFAULT 0"#))
        #expect(sql[0].contains(#"PRIMARY KEY ("id")"#))
    }

    @Test func compositePrimaryKey() throws {
        let design = TableDesign(
            name: "membership",
            columns: [
                ColumnDesign(name: "user_id", type: "INTEGER", isNullable: false, isPrimaryKey: true),
                ColumnDesign(name: "group_id", type: "INTEGER", isNullable: false, isPrimaryKey: true),
            ]
        )
        #expect(try design.statements(driver: .sqlite, dialect: dialect)[0].contains(#"PRIMARY KEY ("user_id", "group_id")"#))
    }

    @Test func foreignKeyWithActions() throws {
        let design = TableDesign(
            name: "orders",
            columns: [ColumnDesign(name: "id", type: "INTEGER", isPrimaryKey: true)],
            foreignKeys: [
                ForeignKeyDesign(
                    column: "user_id", referencedTable: "users", referencedColumn: "id",
                    onDelete: .cascade, onUpdate: .noAction
                ),
            ]
        )
        let sql = try design.statements(driver: .sqlite, dialect: dialect)[0]
        #expect(sql.contains(#"FOREIGN KEY ("user_id") REFERENCES "users" ("id") ON DELETE CASCADE"#))
        #expect(!sql.contains("ON UPDATE"))
    }

    @Test func indexBecomesSeparateStatement() throws {
        let design = TableDesign(
            name: "t",
            columns: [ColumnDesign(name: "a", type: "INTEGER"), ColumnDesign(name: "b", type: "INTEGER")],
            indexes: [IndexDesign(name: "idx_ab", columns: ["a", "b"], isUnique: true)]
        )
        let sql = try design.statements(driver: .sqlite, dialect: dialect)
        #expect(sql.count == 2)
        #expect(sql[1] == #"CREATE UNIQUE INDEX "idx_ab" ON "t" ("a", "b")"#)
    }

    @Test func blankColumnsAndIndexesAreSkipped() throws {
        let design = TableDesign(
            name: "t",
            columns: [
                ColumnDesign(name: "id", type: "INTEGER", isPrimaryKey: true),
                ColumnDesign(name: "  ", type: "TEXT"),
            ],
            indexes: [IndexDesign(name: "", columns: ["id"])]
        )
        let sql = try design.statements(driver: .sqlite, dialect: dialect)
        #expect(sql.count == 1)
        #expect(!sql[0].contains("\"  \""))
    }

    @Test func validationCatchesEmptyAndDuplicates() {
        #expect(TableDesign(name: "", columns: []).validationErrors.contains(.nameMissing))
        let dup = TableDesign(
            name: "t",
            columns: [ColumnDesign(name: "x", type: "INT"), ColumnDesign(name: "X", type: "INT")]
        )
        #expect(dup.validationErrors.contains(.duplicateColumns))
        #expect(!dup.isValid)
    }

    // MARK: Foreign keys

    private func orders(database: String?, key: ForeignKeyDesign) -> TableDesign {
        TableDesign(
            name: "orders", database: database,
            columns: [
                ColumnDesign(name: "id", type: "int", isNullable: false, isPrimaryKey: true),
                ColumnDesign(name: "customer_id", type: "int"),
            ],
            foreignKeys: [key]
        )
    }

    private static let references: [(DriverID, String?, String)] = [
        (.postgres, nil, #"REFERENCES "sales"."customers" ("id")"#),
        (.postgres, "crm", #"REFERENCES "crm"."customers" ("id")"#),
        (.sqlserver, nil, "REFERENCES [sales].[customers] ([id])"),
        (.sqlserver, "crm", "REFERENCES [crm].[customers] ([id])"),
        // MySQL looks for a bare name in the database of the new table.
        (.mysql, nil, "REFERENCES `customers` (`id`)"),
        (.mysql, "sales", "REFERENCES `customers` (`id`)"),
        (.mysql, "crm", "REFERENCES `crm`.`customers` (`id`)"),
    ]

    /// The table a key references is named with its schema, the one of the
    /// new table unless the key names another.
    @Test(arguments: references)
    func createReferencesCarrySchema(driver: DriverID, referencedSchema: String?, expected: String) throws {
        let design = orders(database: "sales", key: ForeignKeyDesign(
            column: "customer_id", referencedSchema: referencedSchema, referencedTable: "customers",
            referencedColumn: "id", onDelete: .cascade
        ))
        let sql = try design.statements(driver: driver, dialect: Self.dialect(of: driver))
        #expect(sql.count == 1)
        #expect(sql[0].contains(expected + " ON DELETE CASCADE"), "\(sql[0])")
    }

    /// The designer opens a new MySQL table without a database of its own,
    /// only with the one it was opened for, whose name can be typed.
    @Test func aTypedOwnDatabaseIsLeftOutOnMySQL() throws {
        var design = orders(database: nil, key: ForeignKeyDesign(
            column: "customer_id", referencedSchema: "sales", referencedTable: "customers", referencedColumn: "id"
        ))
        design.catalog = "sales"
        let sql = try design.statements(driver: .mysql, dialect: MySQLDialect())[0]
        #expect(sql.contains("REFERENCES `customers` (`id`)"), "\(sql)")

        design.catalog = "crm"
        let other = try design.statements(driver: .mysql, dialect: MySQLDialect())[0]
        #expect(other.contains("REFERENCES `sales`.`customers` (`id`)"), "\(other)")
    }

    private static func dialect(of driver: DriverID) -> any SQLDialect {
        switch driver {
        case .postgres: PostgresDialect()
        case .mysql: MySQLDialect()
        case .sqlserver: SQLServerDialect()
        default: SQLiteDialect()
        }
    }

    /// What a key stores for a table that was picked. The new table can still
    /// be moved to another schema, and the key has to stay on the table that
    /// was picked; on MySQL it cannot, and its own database is left out.
    @Test func aPickedTableIsStoredWithItsSchema() {
        let customers = TableRef(database: "sales", name: "customers")
        let own = TableDesign(name: "orders", database: "sales")
        #expect(own.referencedSchema(for: customers, driver: .postgres) == "sales")
        #expect(own.referencedSchema(for: customers, driver: .sqlserver) == "sales")
        #expect(own.referencedSchema(for: customers, driver: .mysql) == nil)
        #expect(own.referencedSchema(for: TableRef(database: "crm", name: "customers"), driver: .mysql) == "crm")
        #expect(own.referencedSchema(for: TableRef(name: "customers"), driver: .sqlite) == nil)

        // A new table on MySQL names no database, only the one the designer
        // was opened for.
        let new = TableDesign(name: "orders", catalog: "sales")
        #expect(new.referencedSchema(for: customers, driver: .mysql) == nil)
        #expect(new.referencedSchema(for: TableRef(database: "crm", name: "customers"), driver: .mysql) == "crm")
        #expect(TableDesign(name: "orders").referencedSchema(for: customers, driver: .mysql) == "sales")
    }

    /// SQL Server lists the tables of the current database, which a USE can
    /// change while the designer is open, and a key cannot leave its own
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-table-transact-sql).
    @Test func onlyTablesOfTheSameDatabaseCanBeReferenced() {
        let here = TableRef(database: "dbo", name: "customers", catalog: "shop")
        let elsewhere = TableRef(database: "dbo", name: "customers", catalog: "archive")
        let design = TableDesign(name: "orders", database: "dbo", catalog: "shop")
        #expect(design.referenceChoices(among: [here, elsewhere]) == [here])
        let listed = [TableRef(database: "sales", name: "customers"), TableRef(database: "crm", name: "customers")]
        #expect(design.referenceChoices(among: listed) == listed)
        #expect(TableDesign(name: "orders").referenceChoices(among: [here, elsewhere]) == [here, elsewhere])
    }

    @Test func sqlServerOffersNoRestrict() {
        #expect(ForeignKeyActionMatrix.actions(for: .sqlserver) == [.noAction, .cascade, .setNull, .setDefault])
    }

    @Test func otherEnginesOfferWhatTheyCarryOut() {
        for driver in [DriverID.postgres, .sqlite, .libsql] {
            #expect(ForeignKeyActionMatrix.actions(for: driver) == [.noAction, .cascade, .setNull, .restrict, .setDefault])
        }
        #expect(ForeignKeyActionMatrix.actions(for: .mysql) == [.noAction, .cascade, .setNull, .restrict])
        #expect(ForeignKeyActionMatrix.actions(for: .dynamodb).isEmpty)
    }

    /// An existing key can have an action that is not offered for new ones.
    @Test func theActionAKeyHasStaysAmongTheChoices() {
        #expect(ForeignKeyActionMatrix.choices(for: .mysql, current: .setDefault)
            == [.noAction, .cascade, .setNull, .restrict, .setDefault])
        #expect(ForeignKeyActionMatrix.choices(for: .mysql, current: .cascade) == [.noAction, .cascade, .setNull, .restrict])
        #expect(ForeignKeyActionMatrix.choices(for: .sqlserver, current: nil) == [nil, .noAction, .cascade, .setNull, .setDefault])
    }

    private func detail(onDelete: ForeignKeyAction?, onUpdate: ForeignKeyAction?) -> TableDetail {
        TableDetail(
            ref: TableRef(database: "sales", name: "orders"),
            columns: [ColumnInfo(name: "customer_id", declaredType: "int", isNullable: true, defaultValue: nil, isPrimaryKey: false)],
            indexes: [],
            foreignKeys: [ForeignKeyInfo(
                column: "customer_id", referencedSchema: "crm", referencedTable: "customers", referencedColumn: "id",
                onDelete: onDelete, onUpdate: onUpdate
            )]
        )
    }

    /// A table opened and left alone keeps its rules and gets no statement,
    /// and its exported CREATE TABLE has them.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite], ForeignKeyAction.allCases)
    func detailKeepsOnDeleteAction(driver: DriverID, action: ForeignKeyAction) throws {
        let design = TableDesign(detail: detail(onDelete: action, onUpdate: .cascade))
        #expect(design.foreignKeys.map(\.onDelete) == [action])
        #expect(design.foreignKeys.map(\.onUpdate) == [.cascade])
        #expect(TableAlteration(original: design, edited: design, driver: driver).plan == SchemaChangePlan())

        let sql = try design.statements(driver: driver, dialect: Self.dialect(of: driver))[0]
        let clause = action == .noAction ? "" : " ON DELETE \(action.rawValue)"
        #expect(sql.hasSuffix("\(clause) ON UPDATE CASCADE\n)"), "\(sql)")
    }

    /// Left out, the clause would mean NO ACTION, which nobody read.
    @Test func anActionThatWasNotReadIsSaidToBeUnknown() throws {
        let design = TableDesign(detail: detail(onDelete: nil, onUpdate: .cascade))
        #expect(design.foreignKeys.map(\.onDelete) == [nil])
        let sql = try design.statements(driver: .mysql, dialect: MySQLDialect())[0]
        #expect(sql.contains("/* ON DELETE unknown */ ON UPDATE CASCADE"), "\(sql)")
    }

    /// A key that is not filled in would be missing from the new table.
    @Test func unfinishedRowsHoldBackANewTable() async throws {
        let complete = ForeignKeyDesign(column: "customer_id", referencedTable: "customers", referencedColumn: "id")
        #expect(orders(database: nil, key: complete).creationPlan(for: .postgres).blocked.isEmpty)
        for blank in [\ForeignKeyDesign.column, \.referencedTable, \.referencedColumn] {
            var key = complete
            key[keyPath: blank] = " "
            #expect(orders(database: nil, key: key).creationPlan(for: .postgres).blocked.map(\.subject) == [.foreignKey(key.id)])
        }
        var design = orders(database: nil, key: complete)
        design.columns.append(ColumnDesign())
        design.indexes = [IndexDesign(name: "idx"), IndexDesign(columns: ["id"])]
        #expect(design.creationPlan(for: .postgres).blocked.map(\.reason) == [.incomplete, .incomplete, .incomplete])

        let connection = RecordedConnection(matching: .contains)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .postgres, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: PostgresDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await #expect(throws: BlockedEditsError.self) { try await design.apply(on: session) }
        #expect(connection.statements.isEmpty)
    }

    /// The app writes no schema changes for DynamoDB.
    @Test func anEngineWithoutTableStatementsGetsNone() throws {
        let design = TableDesign(name: "t", columns: [ColumnDesign(name: "id", type: "S")])
        #expect(design.creationPlan(for: .dynamodb).blocked.map(\.reason) == [.unsupportedEngine])
        #expect(try design.statements(driver: .dynamodb, dialect: dialect).isEmpty)
    }

    /// Every action a new table can be given on SQLite is read back, is
    /// written again by the export, and is what SQLite does when the
    /// referenced row goes.
    @Test func offeredActionsHoldOnSQLite() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-keys-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let fixture = AlterationFixture(session: try await manager.open(.sqlite(path: path)))
        try await fixture.rows("PRAGMA foreign_keys = ON")
        try await fixture.rows("CREATE TABLE customers (id INTEGER PRIMARY KEY)")
        try await fixture.rows("INSERT INTO customers VALUES (0)")
        try await fixture.expectOfferedActionsHold(parent: TableRef(name: "customers"), child: TableRef(name: "orders"))
        await manager.close(fixture.session.id)
    }

    /// `REFERENCES customers` without a column means its primary key. The
    /// key used to be read without a column and left out of the export.
    @Test func aKeyWithoutAColumnKeepsItsPlaceOnSQLite() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-implicit-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let fixture = AlterationFixture(session: try await manager.open(.sqlite(path: path)))
        try await fixture.rows("CREATE TABLE customers (code INTEGER PRIMARY KEY)")
        try await fixture.rows("CREATE TABLE orders (customer INT REFERENCES customers ON DELETE CASCADE)")

        let design = TableDesign(detail: try await fixture.detail(TableRef(name: "orders")))

        #expect(try design.statements(driver: .sqlite, dialect: SQLiteDialect())[0].contains(
            #"FOREIGN KEY ("customer") REFERENCES "customers" ("code") ON DELETE CASCADE"#
        ))
        await manager.close(fixture.session.id)
    }

    @Test func appliesToRealSQLite() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-design-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }

        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path))

        let design = TableDesign(
            name: "widgets",
            columns: [
                ColumnDesign(name: "id", type: "INTEGER", isNullable: false, isPrimaryKey: true),
                ColumnDesign(name: "label", type: "TEXT", isNullable: false),
                ColumnDesign(name: "qty", type: "INTEGER", defaultValue: "0"),
            ],
            indexes: [IndexDesign(name: "idx_label", columns: ["label"], isUnique: true)]
        )
        let executed = try await design.apply(on: session)
        #expect(executed == 2)

        // The table exists and enforces the NOT NULL + default.
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(
            "INSERT INTO widgets (id, label) VALUES (1, 'a')", on: session, autoLimit: nil
        ) where false { if case .rows(let b) = event { rows += b } }
        for try await event in QueryService.execute(
            "SELECT id, label, qty FROM widgets", on: session, autoLimit: nil
        ) {
            if case .rows(let b) = event { rows += b }
        }
        #expect(rows == [[.int(1), .text("a"), .int(0)]])
    }

    @Test func applyRequestsAuthorization() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-design-gate-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path, name: "Orders"), isProduction: true)
        func tables() async throws -> [[BerryValue]] {
            var rows: [[BerryValue]] = []
            for try await event in session.connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'") {
                if case .rows(let batch) = event { rows += batch }
            }
            return rows
        }
        let design = TableDesign(
            name: "widgets",
            columns: [ColumnDesign(name: "id", type: "INTEGER", isNullable: false, isPrimaryKey: true)]
        )

        await #expect(throws: DriverError.self) {
            try await design.apply(on: session)
        }
        #expect(try await tables().isEmpty, "Create on production runs only once approved")

        let prompter = RecordingPrompter(.typeExpectedName)
        let authorization = try #require(await QueryService.authorize(
            design.statements(driver: .sqlite, dialect: session.dialect), on: session, presenter: prompter
        ))
        #expect(try await design.apply(on: session, authorization: authorization) == 1)
        #expect(try await tables() == [[.text("widgets")]])
        #expect(prompter.prompts.count == 1)
        await manager.close(session.id)
    }
}
