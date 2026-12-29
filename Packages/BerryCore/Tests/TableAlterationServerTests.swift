import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// A session on a test server and the statements a test runs around
/// `TableAlteration.apply`. The design always comes from the introspector, as
/// in the app, so a table the introspector cannot read fails the test.
struct AlterationFixture: Sendable {
    let session: Session

    @discardableResult
    func rows(_ sql: String) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    func detail(_ table: TableRef) async throws -> TableDetail {
        try await session.connection.introspector.tableDetail(table)
    }

    func alter(_ table: TableRef, _ edit: (inout TableDesign) throws -> Void) async throws {
        let original = try await TableDesign.load(table, from: session.connection.introspector)
        var edited = original
        try edit(&edited)
        try await TableAlteration(original: original, edited: edited, driver: session.config.driver).apply(on: session)
    }

    /// Creates a copy of `child` for each action the designer offers on this
    /// engine, with a key to `parent`, and checks that the server stores the
    /// action and carries it out. `parent` has an integer key `id` and a row
    /// 0. Opening a created table changes nothing, and its exported CREATE
    /// TABLE makes the same key again. The tables are named after `child`
    /// with a number, and `_copy` for the exported one.
    func expectOfferedActionsHold(parent: TableRef, child: TableRef, checksRows: Bool = true) async throws {
        let driver = session.config.driver
        let dialect = session.dialect
        let parentName = dialect.qualifiedName(of: parent)
        for (index, action) in ForeignKeyActionMatrix.actions(for: driver).enumerated() {
            let table = TableRef(database: child.database, name: "\(child.name)_\(index)")
            var design = TableDesign(name: table.name, database: table.database, columns: [
                ColumnDesign(name: "id", type: "INT", isNullable: false, isPrimaryKey: true),
                ColumnDesign(name: "parent_id", type: "INT", defaultValue: "0"),
            ])
            design.foreignKeys = [ForeignKeyDesign(
                column: "parent_id", referencedSchema: design.referencedSchema(for: parent, driver: driver),
                referencedTable: parent.name, referencedColumn: "id", onDelete: action, onUpdate: action
            )]
            try await design.apply(on: session)

            let opened = TableDesign(detail: try await detail(table))
            #expect(opened.columns.map(\.isNullable) == [false, true])
            let key = try #require(opened.foreignKeys.first)
            // MariaDB stores a key without a clause as RESTRICT, which InnoDB
            // treats as NO ACTION (verified against MariaDB 11.8 and 13.1).
            func asCreated(_ stored: ForeignKeyAction?) -> ForeignKeyAction? {
                guard driver == .mysql, action == .noAction, stored == .restrict else { return stored }
                return .noAction
            }
            #expect(asCreated(key.onDelete) == action)
            #expect(asCreated(key.onUpdate) == action)
            #expect(key.referencedSchema == parent.database)
            #expect(key.referencedTable == parent.name)
            #expect(key.referencedColumn == "id")
            #expect(TableAlteration(original: opened, edited: opened, driver: driver).plan == SchemaChangePlan())

            var copy = opened
            copy.name += "_copy"
            copy.indexes = []
            for sql in try copy.statements(driver: driver, dialect: dialect) { try await rows(sql) }
            #expect(try await detail(TableRef(database: child.database, name: copy.name)).foreignKeys
                == detail(table).foreignKeys)

            guard checksRows else { continue }
            let name = dialect.qualifiedName(of: table)
            let id = index + 1
            try await rows("INSERT INTO \(parentName) (id) VALUES (\(id))")
            try await rows("INSERT INTO \(name) (id, parent_id) VALUES (1, \(id))")
            let delete = "DELETE FROM \(parentName) WHERE id = \(id)"
            let left = "SELECT parent_id FROM \(name)"
            switch action {
            case .noAction, .restrict:
                await #expect(throws: DriverError.self, "\(action)") { try await rows(delete) }
                #expect(try await rows(left) == [[.int(Int64(id))]])
            case .cascade:
                try await rows(delete)
                #expect(try await rows(left).isEmpty)
            case .setNull:
                try await rows(delete)
                #expect(try await rows(left) == [[.null]])
            case .setDefault:
                try await rows(delete)
                #expect(try await rows(left) == [[.int(0)]])
            }
        }
    }

    /// The names `expectOfferedActionsHold` gives its tables.
    static func tablesOfOfferedActions(child: String) -> [String] {
        ForeignKeyAction.allCases.indices.flatMap { ["\(child)_\($0)_copy", "\(child)_\($0)"] }
    }

    static func uniqueName(_ prefix: String) -> String {
        "\(prefix)_\(UUID().uuidString.prefix(8).lowercased())"
    }

    /// `username` is another login of the server with the same password.
    static func config(_ driver: DriverID, _ server: TestServer, username: String? = nil) -> ConnectionConfig {
        ConnectionConfig(
            driver: driver, name: server.label, host: server.host, port: server.port,
            username: username ?? server.username, password: server.password, database: server.database
        )
    }

    /// Runs `setup` and `body`, and `cleanup` whatever they throw.
    static func run(
        _ config: ConnectionConfig, setup: [String], cleanup: [String], _ body: (AlterationFixture) async throws -> Void
    ) async throws {
        let manager = ConnectionManager()
        let fixture = AlterationFixture(session: try await manager.open(config))
        var failure: (any Error)?
        do {
            for sql in setup { try await fixture.rows(sql) }
            try await body(fixture)
        } catch {
            failure = error
        }
        for sql in cleanup { _ = try? await fixture.rows(sql) }
        await manager.close(fixture.session.id)
        if let failure { throw failure }
    }
}

extension TableDesign {
    /// Renames the column `name`, or fails the test when there is none.
    fileprivate mutating func rename(column name: String, to newName: String) throws {
        let index = try #require(columns.firstIndex { $0.name == name })
        columns[index].name = newName
    }

    fileprivate mutating func removeColumn(_ name: String) { columns.removeAll { $0.name == name } }
    fileprivate mutating func removeIndex(_ name: String) { indexes.removeAll { $0.name == name } }
}

@Suite("Table alteration on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresTableAlterationTests {
    /// Two schemas hold a table `orders` with an index `idx_a`. The first is
    /// ahead of the other on the search path, so an index named without its
    /// schema is the first one's.
    private func withTwoSchemas(
        _ server: TestServer, _ body: (AlterationFixture, _ first: TableRef, _ sales: TableRef) async throws -> Void
    ) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let first = AlterationFixture.uniqueName("berry_first")
        let sales = AlterationFixture.uniqueName("berry_sales")
        let setup = ["CREATE SCHEMA \(first)", "CREATE SCHEMA \(sales)", "SET search_path TO \(first), \(sales)"]
            + [first, sales].flatMap { schema in
                [
                    "CREATE TABLE \(schema).customers (id int PRIMARY KEY)",
                    "INSERT INTO \(schema).customers VALUES (7)",
                    """
                    CREATE TABLE \(schema).orders (
                        id int PRIMARY KEY, customer_id int REFERENCES \(schema).customers (id), code text UNIQUE, note text
                    )
                    """,
                    "CREATE INDEX idx_a ON \(schema).orders (customer_id)",
                    "INSERT INTO \(schema).orders VALUES (1, 7, 'x', 'kept')",
                ]
            }
        try await AlterationFixture.run(
            AlterationFixture.config(.postgres, server), setup: setup,
            cleanup: [first, sales].map { "DROP SCHEMA IF EXISTS \($0) CASCADE" }
        ) { fixture in
            try await body(
                fixture, TableRef(database: first, name: "orders"), TableRef(database: sales, name: "orders")
            )
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func renameKeepsRowsIndexAndKey(server: TestServer) async throws {
        try await withTwoSchemas(server) { fixture, first, sales in
            let before = try await fixture.detail(first)

            try await fixture.alter(sales) { try $0.rename(column: "customer_id", to: "client_id") }

            let after = try await fixture.detail(sales)
            #expect(after.indexes.first { $0.name == "idx_a" }?.columns == ["client_id"])
            #expect(after.foreignKeys.map(\.column) == ["client_id"])
            #expect(try await fixture.rows("SELECT client_id FROM \(sales.database ?? "").orders") == [[.int(7)]])
            let untouched = try await fixture.detail(first)
            #expect(untouched.columns == before.columns)
            #expect(untouched.indexes == before.indexes)
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func indexStatementsReachTheIndexOfTheTable(server: TestServer) async throws {
        try await withTwoSchemas(server) { fixture, first, sales in
            func hasIndex(_ name: String, _ table: TableRef) async throws -> Bool {
                try await fixture.detail(table).indexes.contains { $0.name == name }
            }
            try await fixture.alter(sales) { design in
                let index = try #require(design.indexes.firstIndex { $0.name == "idx_a" })
                design.indexes[index].name = "idx_b"
            }
            #expect(try await hasIndex("idx_b", sales))
            #expect(try await hasIndex("idx_a", first))

            try await fixture.alter(sales) { $0.indexes.removeAll { $0.name == "idx_b" } }
            #expect(try await !hasIndex("idx_b", sales))

            // The names are the same again, and only this one is dropped.
            try await fixture.rows("CREATE INDEX idx_a ON \(sales.database ?? "").orders (note)")
            try await fixture.alter(sales) { $0.removeIndex("idx_a") }
            #expect(try await !hasIndex("idx_a", sales))
            #expect(try await hasIndex("idx_a", first))
        }
    }

    /// The new key points to `customers` of the table's own schema, not to
    /// the one the search path finds first.
    @Test(arguments: TestServer.postgresFamily)
    func aNewKeyReferencesTheTablesOwnSchema(server: TestServer) async throws {
        try await withTwoSchemas(server) { fixture, _, sales in
            try await fixture.alter(sales) { design in
                design.columns.append(ColumnDesign(name: "payer_id", type: "int"))
                design.foreignKeys.append(ForeignKeyDesign(
                    column: "payer_id", referencedTable: "customers", referencedColumn: "id"
                ))
            }
            let key = try #require(try await fixture.detail(sales).foreignKeys.first { $0.column == "payer_id" })
            #expect(key.referencedSchema == sales.database)
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aNewTableGetsTheActionsThatAreOffered(server: TestServer) async throws {
        try await withTwoSchemas(server) { fixture, first, sales in
            try await fixture.rows("INSERT INTO \(sales.database ?? "").customers VALUES (0)")
            try await fixture.expectOfferedActionsHold(
                parent: TableRef(database: sales.database, name: "customers"),
                child: TableRef(database: sales.database, name: "made")
            )
            // A key to the other schema that holds a table of this name.
            try await TableDesign(
                name: "crossing", database: sales.database, columns: [ColumnDesign(name: "customer_id", type: "int")],
                foreignKeys: [ForeignKeyDesign(
                    column: "customer_id", referencedSchema: first.database, referencedTable: "customers",
                    referencedColumn: "id", onDelete: .cascade
                )]
            ).apply(on: fixture.session)
            let key = try #require(try await fixture.detail(TableRef(database: sales.database, name: "crossing")).foreignKeys.first)
            #expect(key.referencedSchema == first.database)
            #expect(key.onDelete == .cascade)
        }
    }

    /// `code` has the index of a UNIQUE constraint and `customer_id` a foreign
    /// key. Both go with their column, and so does `idx_a`, whose name another
    /// index then takes.
    @Test(arguments: TestServer.postgresFamily)
    func constraintsGoWithTheirColumn(server: TestServer) async throws {
        try await withTwoSchemas(server) { fixture, _, sales in
            try await fixture.rows("CREATE INDEX idx_note ON \(sales.database ?? "").orders (note)")
            let unique = try #require(try await fixture.detail(sales).indexes.first { $0.columns == ["code"] }).name
            try await fixture.alter(sales) { design in
                design.removeColumn("code")
                design.removeColumn("customer_id")
                design.removeIndex(unique)
                design.removeIndex("idx_a")
                design.foreignKeys = []
                try design.rename(column: "note", to: "code")
                let index = try #require(design.indexes.firstIndex { $0.name == "idx_note" })
                design.indexes[index].name = "idx_a"
            }
            let after = try await fixture.detail(sales)
            #expect(after.columns.map(\.name) == ["id", "code"])
            #expect(after.indexes.count == 2)
            #expect(after.indexes.first { $0.name == "idx_a" }?.columns == ["code"])
            #expect(after.foreignKeys.isEmpty)
            #expect(try await fixture.rows("SELECT code FROM \(sales.database ?? "").orders") == [[.text("kept")]])
        }
    }
}

@Suite("Table alteration on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLTableAlterationTests {
    private func withTable(
        _ server: TestServer, _ body: (AlterationFixture, _ table: TableRef, _ parent: String) async throws -> Void
    ) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let name = AlterationFixture.uniqueName("berry_alter")
        let parent = name + "_parent"
        try await AlterationFixture.run(
            AlterationFixture.config(.mysql, server),
            setup: [
                "CREATE TABLE `\(parent)` (id INT PRIMARY KEY) ENGINE = InnoDB",
                "INSERT INTO `\(parent)` VALUES (7), (8)",
                """
                CREATE TABLE `\(name)` (
                    id INT PRIMARY KEY, parent_id INT, code INT, note INT, INDEX idx_parent (parent_id), INDEX idx_note (note),
                    FOREIGN KEY (parent_id) REFERENCES `\(parent)` (id)
                ) ENGINE = InnoDB
                """,
                "INSERT INTO `\(name)` VALUES (1, 7, 8, 9)",
            ],
            cleanup: ["DROP TABLE IF EXISTS `\(name)`", "DROP TABLE IF EXISTS `\(parent)`"]
        ) { fixture in
            // The app lists each table with its database.
            try await body(fixture, TableRef(database: server.database, name: name), parent)
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func renameKeepsRowsIndexAndKey(server: TestServer) async throws {
        try await withTable(server) { fixture, table, _ in
            try await fixture.alter(table) { design in
                try design.rename(column: "parent_id", to: "owner_id")
                let index = try #require(design.indexes.firstIndex { $0.name == "idx_note" })
                design.indexes[index].name = "idx_renamed"
            }
            let after = try await fixture.detail(table)
            #expect(after.columns.map(\.name) == ["id", "owner_id", "code", "note"])
            #expect(after.indexes.first { $0.name == "idx_parent" }?.columns == ["owner_id"])
            #expect(after.indexes.contains { $0.name == "idx_renamed" })
            #expect(after.foreignKeys.map(\.column) == ["owner_id"])
            #expect(try await fixture.rows("SELECT owner_id FROM `\(table.name)`") == [[.int(7)]])
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aNewTableGetsTheActionsThatAreOffered(server: TestServer) async throws {
        try await withTable(server) { fixture, table, parent in
            let made = table.name + "_made"
            try await fixture.rows("INSERT INTO `\(parent)` VALUES (0)")
            try await fixture.rows("DELETE FROM `\(table.name)`")
            try await fixture.rows("DELETE FROM `\(parent)` WHERE id <> 0")
            var failure: (any Error)?
            do {
                try await fixture.expectOfferedActionsHold(
                    parent: TableRef(database: server.database, name: parent),
                    child: TableRef(database: server.database, name: made)
                )
            } catch {
                failure = error
            }
            for name in AlterationFixture.tablesOfOfferedActions(child: made) {
                try await fixture.rows("DROP TABLE IF EXISTS `\(name)`")
            }
            if let failure { throw failure }
        }
    }

    /// MariaDB lists the keys of a table to a user who may only read it, and
    /// not their actions (verified against MariaDB 11.8 and 13.1). They are
    /// unknown then, not NO ACTION.
    @Test(arguments: TestServer.mysqlFamily)
    func anActionTheUserMaySeeNothingOfIsUnknown(server: TestServer) async throws {
        try await withTable(server) { fixture, table, parent in
            let child = table.name + "_child"
            let user = AlterationFixture.uniqueName("berry_ro")
            let database = try #require(server.database)
            var failure: (any Error)?
            do {
                for sql in [
                    "CREATE TABLE `\(child)` (a INT, FOREIGN KEY (a) REFERENCES `\(parent)` (id) ON DELETE CASCADE) ENGINE = InnoDB",
                    "CREATE USER '\(user)'@'%' IDENTIFIED BY '\(server.password)'",
                    "GRANT SELECT ON `\(database)`.* TO '\(user)'@'%'",
                ] { try await fixture.rows(sql) }
                let reader = ConnectionConfig(
                    driver: .mysql, name: server.label, host: server.host, port: server.port,
                    username: user, password: server.password, database: database
                )
                try await AlterationFixture.run(reader, setup: [], cleanup: []) { reader in
                    let key = try #require(try await reader.detail(TableRef(database: database, name: child)).foreignKeys.first)
                    #expect(key.referencedTable == parent)
                    if key.onDelete != .cascade {
                        #expect(key.onDelete == nil)
                        #expect(key.onUpdate == nil)
                    }
                }
            } catch {
                failure = error
            }
            _ = try? await fixture.rows("DROP USER '\(user)'@'%'")
            _ = try? await fixture.rows("DROP TABLE IF EXISTS `\(child)`")
            if let failure { throw failure }
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func twoColumnsSwapNames(server: TestServer) async throws {
        try await withTable(server) { fixture, table, _ in
            try await fixture.alter(table) { design in
                try design.rename(column: "code", to: "swap")
                try design.rename(column: "note", to: "code")
                try design.rename(column: "swap", to: "note")
            }
            #expect(try await fixture.rows("SELECT code, note FROM `\(table.name)`") == [[.int(9), .int(8)]])
            // Each index stays on the column it was on.
            #expect(try await fixture.detail(table).indexes.first { $0.name == "idx_note" }?.columns == ["code"])
        }
    }

    /// Every kind of clause in one ALTER TABLE: the server has to read the
    /// drops by the old names and the new index and key by the final ones.
    @Test(arguments: TestServer.mysqlFamily)
    func oneStatementTakesEveryKindOfChange(server: TestServer) async throws {
        try await withTable(server) { fixture, table, parent in
            try await fixture.alter(table) { design in
                design.removeColumn("note")
                design.removeIndex("idx_note")
                try design.rename(column: "code", to: "note")
                design.columns.append(ColumnDesign(name: "code", type: "INT"))
                design.indexes.append(IndexDesign(name: "idx_note", columns: ["note", "code"], isUnique: true))
                design.foreignKeys.append(ForeignKeyDesign(column: "note", referencedTable: parent, referencedColumn: "id"))
            }
            let after = try await fixture.detail(table)
            #expect(after.columns.map(\.name) == ["id", "parent_id", "note", "code"])
            #expect(after.indexes.first { $0.name == "idx_note" } == IndexInfo(
                name: "idx_note", isUnique: true, columns: ["note", "code"]
            ))
            #expect(Set(after.foreignKeys.map(\.column)) == ["parent_id", "note"])
            #expect(try await fixture.rows("SELECT note, code FROM `\(table.name)`") == [[.int(8), .null]])
        }
    }

    /// The old index and its name go in the same ALTER TABLE that gives the
    /// name to another index.
    @Test(arguments: TestServer.mysqlFamily)
    func anIndexTakesTheNameOfARemovedOne(server: TestServer) async throws {
        try await withTable(server) { fixture, table, _ in
            try await fixture.alter(table) { design in
                design.removeColumn("note")
                design.removeIndex("idx_note")
                let index = try #require(design.indexes.firstIndex { $0.name == "idx_parent" })
                design.indexes[index].name = "idx_note"
            }
            let after = try await fixture.detail(table)
            #expect(after.indexes.first { $0.name == "idx_note" }?.columns == ["parent_id"])
            #expect(!after.indexes.contains { $0.name == "idx_parent" })
        }
    }

    /// The last clause names a type that does not exist, so the rename and
    /// the drop before it are not applied either.
    @Test(arguments: TestServer.mysqlFamily)
    func aRefusedAlterLeavesTheTableAsItWas(server: TestServer) async throws {
        try await withTable(server) { fixture, table, _ in
            let before = try await fixture.detail(table)
            await #expect(throws: DriverError.self) {
                try await fixture.alter(table) { design in
                    design.removeColumn("code")
                    try design.rename(column: "note", to: "comment")
                    design.columns.append(ColumnDesign(name: "broken", type: "berry_no_such_type"))
                }
            }
            let after = try await fixture.detail(table)
            #expect(after.columns == before.columns)
            #expect(after.indexes == before.indexes)
            #expect(try await fixture.rows("SELECT code, note FROM `\(table.name)`") == [[.int(8), .int(9)]])
        }
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Table alteration on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerTableAlterationTests {
    /// The tables are in a schema that is not the user's default one, which
    /// has a table of the parent's name too.
    @Test(arguments: TestServer.sqlServerFamily)
    func aNewTableGetsTheActionsThatAreOffered(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let schema = AlterationFixture.uniqueName("berry_sales")
        let parent = AlterationFixture.uniqueName("berry_customers")
        try await AlterationFixture.run(
            AlterationFixture.config(.sqlserver, server),
            setup: [
                "CREATE SCHEMA [\(schema)]",
                "CREATE TABLE dbo.[\(parent)] (id INT PRIMARY KEY)",
                "CREATE TABLE [\(schema)].[\(parent)] (id INT PRIMARY KEY)",
                "INSERT INTO [\(schema)].[\(parent)] VALUES (0)",
            ],
            cleanup: AlterationFixture.tablesOfOfferedActions(child: "made").map { "DROP TABLE IF EXISTS [\(schema)].[\($0)]" }
                + ["DROP TABLE IF EXISTS [\(schema)].[\(parent)]", "DROP TABLE IF EXISTS dbo.[\(parent)]", "DROP SCHEMA [\(schema)]"]
        ) { fixture in
            try await fixture.expectOfferedActionsHold(
                parent: TableRef(database: schema, name: parent), child: TableRef(database: schema, name: "made")
            )
        }
    }

    /// The name holds the characters that would end or split an unquoted
    /// part of the path `sp_rename` takes.
    @Test(arguments: TestServer.sqlServerFamily, ["berry_alter", "berry.alter]it's"])
    func renameKeepsRowsIndexAndKey(server: TestServer, prefix: String) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let table = TableRef(database: "dbo", name: AlterationFixture.uniqueName(prefix))
        let dialect = SQLServerDialect()
        let quoted = dialect.qualifiedName(of: table)
        let parent = dialect.qualifiedName(of: TableRef(database: "dbo", name: table.name + "_parent"))
        try await AlterationFixture.run(
            AlterationFixture.config(.sqlserver, server),
            setup: [
                "CREATE TABLE \(parent) (id INT PRIMARY KEY)",
                "INSERT INTO \(parent) VALUES (7)",
                "CREATE TABLE \(quoted) (id INT PRIMARY KEY, [parent.id] INT REFERENCES \(parent) (id), code INT, note INT)",
                "CREATE INDEX [idx.a] ON \(quoted) ([parent.id])",
                "CREATE INDEX idx_code ON \(quoted) (code)",
                "INSERT INTO \(quoted) VALUES (1, 7, 8, 9)",
            ],
            cleanup: ["DROP TABLE IF EXISTS \(quoted)", "DROP TABLE IF EXISTS \(parent)"]
        ) { fixture in
            try await fixture.alter(table) { design in
                try design.rename(column: "parent.id", to: "owner.id")
                let index = try #require(design.indexes.firstIndex { $0.name == "idx.a" })
                design.indexes[index].name = "idx.b"
                design.removeColumn("code")
                design.removeIndex("idx_code")
                try design.rename(column: "note", to: "Note")
            }

            let after = try await fixture.detail(table)
            #expect(after.columns.map(\.name) == ["id", "owner.id", "Note"])
            #expect(after.indexes.first { $0.name == "idx.b" }?.columns == ["owner.id"])
            #expect(!after.indexes.contains { ["idx.a", "idx_code"].contains($0.name) })
            #expect(after.foreignKeys.map(\.column) == ["owner.id"])
            #expect(try await fixture.rows("SELECT [owner.id], Note FROM \(quoted)") == [[.int(7), .int(9)]])
            #expect(try await fixture.rows("SELECT @@TRANCOUNT") == [[.int(0)]])

            // A step that fails undoes the rename before it.
            await #expect(throws: DriverError.self) {
                try await fixture.alter(table) { design in
                    try design.rename(column: "owner.id", to: "again")
                    design.columns.append(ColumnDesign(name: "broken", type: "berry_no_such_type"))
                }
            }
            #expect(try await fixture.detail(table).columns.map(\.name) == ["id", "owner.id", "Note"])
        }
    }
}

@Suite("Table alteration on libSQL", .serialized, .enabled(if: LibSQLTestServer.libsql != nil), .oneAtATimeOnLibSQL)
struct LibSQLTableAlterationTests {
    /// Whether the server enforces keys is a setting of the server, so only
    /// what it stores is checked.
    @Test func aNewTableGetsTheActionsThatAreOffered() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        let parent = AlterationFixture.uniqueName("berry_customers")
        let child = AlterationFixture.uniqueName("berry_made")
        try await AlterationFixture.run(
            .libsql(
                host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
            ),
            setup: ["CREATE TABLE \(parent) (id INTEGER PRIMARY KEY)"],
            cleanup: (AlterationFixture.tablesOfOfferedActions(child: child) + [parent]).map { "DROP TABLE IF EXISTS \($0)" }
        ) { fixture in
            try await fixture.expectOfferedActionsHold(
                parent: TableRef(name: parent), child: TableRef(name: child), checksRows: false
            )
        }
    }

    @Test func renameKeepsRowsIndexAndKey() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        let table = TableRef(name: AlterationFixture.uniqueName("berry_alter"))
        let parent = table.name + "_parent"
        try await AlterationFixture.run(
            .libsql(
                host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
            ),
            setup: [
                "CREATE TABLE \(parent) (id INTEGER PRIMARY KEY)",
                "INSERT INTO \(parent) VALUES (7)",
                "CREATE TABLE \(table.name) (id INTEGER PRIMARY KEY, parent_id INT REFERENCES \(parent) (id), code INT)",
                "CREATE INDEX idx_\(table.name) ON \(table.name) (parent_id)",
                "INSERT INTO \(table.name) VALUES (1, 7, 8)",
            ],
            cleanup: ["DROP TABLE IF EXISTS \(table.name)", "DROP TABLE IF EXISTS \(parent)"]
        ) { fixture in
            try await fixture.alter(table) { design in
                design.removeColumn("code")
                try design.rename(column: "parent_id", to: "code")
            }
            let after = try await fixture.detail(table)
            #expect(after.columns.map(\.name) == ["id", "code"])
            #expect(after.indexes.map(\.columns) == [["code"]])
            #expect(after.foreignKeys.map(\.column) == ["code"])
            #expect(try await fixture.rows("SELECT code FROM \(table.name)") == [[.int(7)]])
        }
    }
}

extension LibSQLTableAlterationTests {
    /// The server refuses the column by itself: its setting cannot be changed
    /// and is off.
    @Test func aColumnThatAViewUsesStays() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        let table = TableRef(name: AlterationFixture.uniqueName("berry_viewed"))
        let view = table.name + "_view"
        try await AlterationFixture.run(
            .libsql(
                host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
            ),
            setup: [
                "CREATE TABLE \(table.name) (id INTEGER PRIMARY KEY, code INT, note TEXT)",
                "CREATE VIEW \(view) AS SELECT code FROM \(table.name)",
            ],
            cleanup: ["DROP VIEW IF EXISTS \(view)", "DROP TABLE IF EXISTS \(table.name)"]
        ) { fixture in
            #expect(try await fixture.rows("PRAGMA legacy_alter_table") == [[.int(0)]])
            let error = await #expect(throws: DriverError.self) { try await fixture.alter(table) { $0.removeColumn("code") } }
            #expect(error?.localizedDescription.contains(view) == true)
            try await fixture.alter(table) { $0.removeColumn("note") }
            #expect(try await fixture.detail(table).columns.map(\.name) == ["id", "code"])
            #expect(try await fixture.rows("SELECT code FROM \(view)").isEmpty)
        }
    }
}

// MARK: - Changes of a column

extension AlterationFixture {
    fileprivate func design(_ table: TableRef) async throws -> TableDesign {
        try await TableDesign.load(table, from: session.connection.introspector)
    }

    fileprivate func change(_ column: String, of table: TableRef, _ edit: (inout ColumnDesign) -> Void) async throws {
        try await alter(table) { design in
            let index = try #require(design.columns.firstIndex { $0.name == column })
            edit(&design.columns[index])
        }
    }

    /// The change is refused with `reason` and nothing is sent.
    fileprivate func expectBlocked(
        _ column: String, of table: TableRef, _ reason: BlockedEdit.Reason, _ edit: (inout ColumnDesign) -> Void
    ) async throws {
        let error = try await #require(throws: BlockedEditsError.self) { try await change(column, of: table, edit) }
        #expect(error.edits.map(\.reason) == [reason])
    }
}

@Suite("Change of a column on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresColumnChangeTests {
    @Test(arguments: TestServer.postgresFamily)
    func onlyTheEditedPartChanges(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = AlterationFixture.uniqueName("berry_change")
        let table = TableRef(database: schema, name: "t")
        try await AlterationFixture.run(AlterationFixture.config(.postgres, server), setup: [
            "CREATE SCHEMA \(schema)",
            """
            CREATE TABLE \(schema).t (
                id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, code varchar(50) COLLATE "C" NOT NULL DEFAULT 'x', n text DEFAULT '7',
                seen int, base int DEFAULT 1, doubled int GENERATED ALWAYS AS (base * 2) STORED)
            """,
            "COMMENT ON COLUMN \(schema).t.code IS 'kept'",
            "ALTER TABLE \(schema).t ALTER COLUMN code SET STORAGE EXTERNAL, ALTER COLUMN code SET COMPRESSION lz4",
            "INSERT INTO \(schema).t (code, n) VALUES ('a', '12')",
            "CREATE VIEW \(schema).v AS SELECT seen FROM \(schema).t",
        ], cleanup: ["DROP SCHEMA \(schema) CASCADE"]) { fixture in
            let before = try await fixture.design(table)
            #expect(before.columns.map(\.type) == ["integer", "character varying(50)", "text", "integer", "integer", "integer"])
            #expect(before.columns[1].defaultValue == "'x'::character varying")

            try await fixture.change("code", of: table) { ($0.name, $0.type) = ("sku", "varchar(80)") }
            try await fixture.change("id", of: table) { $0.type = "bigint" }
            let after = try await fixture.design(table)
            #expect(after.columns[1].type == "character varying(80)" && after.columns[1].defaultValue == before.columns[1].defaultValue)
            #expect(!after.columns[1].isNullable && after.columns[1].definition?.collation == before.columns[1].definition?.collation)
            #expect(before.columns[1].definition?.settings == ["SET STORAGE EXTERNAL", "SET COMPRESSION lz4"])
            #expect(after.columns[1].definition?.settings == before.columns[1].definition?.settings)
            #expect(try await fixture.rows("""
            SELECT col_description('\(schema).t'::regclass, 2),
                   (SELECT attidentity::text FROM pg_attribute WHERE attrelid = '\(schema).t'::regclass AND attnum = 1)
            """) == [[.text("kept"), .text("a")]])

            // The server converts no text to a number by itself, and says so.
            await #expect(throws: DriverError.self) { try await fixture.change("n", of: table) { $0.type = "integer" } }
            #expect(try await fixture.rows("SELECT n FROM \(schema).t") == [[.text("12")]])
            await #expect(throws: DriverError.self) { try await fixture.change("seen", of: table) { $0.type = "text" } }
            #expect(try await fixture.rows("SELECT count(*) FROM \(schema).v") == [[.int(1)]])
            await #expect(throws: DriverError.self) { try await fixture.change("seen", of: table) { $0.isNullable = false } }
            try await fixture.expectBlocked("doubled", of: table, .columnIsGenerated) { $0.type = "bigint" }
            #expect(try await fixture.design(table).hasSameDefinition(as: after))
        }
    }
}

@Suite("Change of a column on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLColumnChangeTests {
    @Test(arguments: TestServer.mysqlFamily)
    func onlyTheEditedPartChanges(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let table = TableRef(database: server.database, name: AlterationFixture.uniqueName("berry_change"))
        let name = "`\(table.name)`"
        try await AlterationFixture.run(AlterationFixture.config(.mysql, server), setup: [
            """
            CREATE TABLE \(name) (
                id int NOT NULL AUTO_INCREMENT PRIMARY KEY,
                code varchar(50) CHARACTER SET latin1 COLLATE latin1_bin NOT NULL DEFAULT 'it''s\\\\' COMMENT 'a ''b'', (c)',
                n varchar(9), seen timestamp NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP,
                base int DEFAULT 1, doubled int AS (base * 2) STORED, INDEX idx_code (code)
            ) ENGINE = InnoDB
            """,
            "INSERT INTO \(name) (code, n) VALUES ('a', 'word')",
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            /// Each column as the server writes it, without the type.
            func rest(_ design: TableDesign) -> [[String]] {
                design.columns.map { $0.definition?.text?.clauses.map(\.text) ?? [] }
            }
            let before = try await fixture.design(table)
            #expect(before.columns[1].type == "varchar(50)" && before.columns[1].defaultValue == #"'it''s\\'"#)

            try await fixture.change("id", of: table) { $0.type = "bigint" }
            try await fixture.change("code", of: table) { ($0.name, $0.type) = ("sku", "varchar(80)") }
            try await fixture.change("seen", of: table) { $0.type = "datetime" }
            let after = try await fixture.design(table)
            #expect(after.columns.map(\.name) == ["id", "sku", "n", "seen", "base", "doubled"])
            #expect(after.columns[1].type == "varchar(80)" && after.columns[0].type.hasPrefix("bigint"))
            #expect(rest(after)[0...2] == rest(before)[0...2])
            #expect(after.columns[3].definition?.text?.has(.onUpdate) == true)
            #expect(after.indexes.first { $0.name == "idx_code" }?.columns == ["sku"])

            await #expect(throws: DriverError.self) { try await fixture.change("n", of: table) { $0.type = "int" } }
            #expect(try await fixture.rows("SELECT n FROM \(name)") == [[.text("word")]])
            try await fixture.expectBlocked("doubled", of: table, .columnIsGenerated) { $0.isNullable = false }
            #expect(try await fixture.design(table).hasSameDefinition(as: after))

            // The doubled backslash of the default would be read as two.
            try await fixture.rows("SET SESSION sql_mode = CONCAT(@@sql_mode, ',NO_BACKSLASH_ESCAPES')")
            try await fixture.expectBlocked("sku", of: table, .columnHas("NO_BACKSLASH_ESCAPES")) { $0.type = "varchar(90)" }

            // What strict mode refused above is stored as 0 without it.
            #expect(after.columns.allSatisfy { $0.definition?.replacesValues == false })
            try await fixture.rows("SET SESSION sql_mode = ''")
            #expect(try await fixture.design(table).columns.allSatisfy { $0.definition?.replacesValues == true })
            try await fixture.change("n", of: table) { $0.type = "int" }
            #expect(try await fixture.rows("SELECT n FROM \(name)") == [[.int(0)]])
        }
    }
}

extension MySQLColumnChangeTests {
    /// MariaDB leaves these attributes out of SHOW CREATE TABLE in such a
    /// mode, and a change has to repeat them.
    @Test(arguments: TestServer.mysqlFamily)
    func aModeOfTheSessionTakesNothingFromAColumn(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let table = TableRef(database: server.database, name: AlterationFixture.uniqueName("berry_mode"))
        let name = "`\(table.name)`"
        try await AlterationFixture.run(AlterationFixture.config(.mysql, server), setup: [
            """
            CREATE TABLE \(name) (
                id int NOT NULL AUTO_INCREMENT PRIMARY KEY, spare int DEFAULT 1 INVISIBLE,
                seen timestamp NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP, born date,
                tag varchar(40) DEFAULT (concat('a', 'b')), CHECK (trim(tag) <> 'x')
            ) ENGINE = InnoDB
            """,
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let extras = "SELECT UPPER(EXTRA) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() "
                + "AND TABLE_NAME = '\(table.name)' ORDER BY ORDINAL_POSITION"
            var isWide = true
            for mode in ["ANSI", "NO_FIELD_OPTIONS", "ORACLE"] {
                // MySQL 8 has only the first.
                guard (try? await fixture.rows("SET SESSION sql_mode = '\(mode)'")) != nil else { continue }
                try await fixture.change("id", of: table) { $0.type = isWide ? "bigint" : "int" }
                try await fixture.change("spare", of: table) { $0.type = isWide ? "bigint" : "int" }
                try await fixture.change("seen", of: table) { $0.type = isWide ? "datetime" : "timestamp" }
                let found = try await fixture.rows(extras).map { $0.first?.displayString ?? "" }
                #expect(found[0].contains("AUTO_INCREMENT"), "\(mode)")
                #expect(found[1].contains("INVISIBLE"), "\(mode)")
                #expect(found[2].contains("ON UPDATE CURRENT_TIMESTAMP"), "\(mode)")
                // There a `date` written back would be a `datetime`, and
                // `concat` another function.
                if mode == "ORACLE" {
                    try await fixture.expectBlocked("born", of: table, .columnHas("sql_mode = ORACLE")) { $0.isNullable = false }
                    try await fixture.expectBlocked("tag", of: table, .columnHas("sql_mode = ORACLE")) { $0.type = "varchar(50)" }
                    #expect(try await fixture.design(table).checks?.map(\.obstacle) == ["sql_mode = ORACLE"])
                }
                isWide.toggle()
            }
        }
    }
}

extension PostgresColumnChangeTests {
    @Test(arguments: TestServer.postgresFamily)
    func aWidenedSerialColumnKeepsItsSequence(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = AlterationFixture.uniqueName("berry_serial")
        try await AlterationFixture.run(AlterationFixture.config(.postgres, server), setup: [
            "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).t (id serial PRIMARY KEY)",
        ], cleanup: ["DROP SCHEMA \(schema) CASCADE"]) { fixture in
            let table = TableRef(database: schema, name: "t")
            let original = try await fixture.design(table)
            var edited = original
            edited.columns[0].type = "bigint"
            let planned = try TableAlteration(original: original, edited: edited, driver: .postgres)
                .plannedStatements(dialect: fixture.session.dialect)
            #expect(planned.contains { $0.risks.contains(.sequenceKept(column: "id")) })
            try await fixture.change("id", of: table) { $0.type = "bigint" }
            #expect(try await fixture.design(table).columns.map(\.type) == ["bigint"])
            #expect(try await fixture.rows("SELECT data_type::text FROM pg_sequences WHERE schemaname = '\(schema)'") == [[.text("integer")]])
        }
    }
}

extension MySQLColumnChangeTests {
    /// The servers write the quote in each of these as `\'`. Read as the end
    /// of the string, it would make the columns behind it unreadable.
    @Test(arguments: TestServer.mysqlFamily)
    func quotesInExpressionsAreReadWhole(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let table = TableRef(database: server.database, name: AlterationFixture.uniqueName("berry_quote"))
        let name = "`\(table.name)`"
        try await AlterationFixture.run(AlterationFixture.config(.mysql, server), setup: [
            """
            CREATE TABLE \(name) (
                id int PRIMARY KEY, a varchar(20) DEFAULT (concat('it''s')), b varchar(20) CHECK (b <> 'it''s'),
                c varchar(40) AS (concat(b, 'o''clock')) STORED, d int DEFAULT 1, CHECK (b <> 'who''s')
            ) ENGINE = InnoDB
            """,
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let before = try await fixture.design(table)
            #expect(before.columns.map { $0.definition?.text != nil } == [true, true, true, true, true])
            #expect(before.columns.map { $0.definition?.obstacle } == [nil, nil, nil, .generated, nil])
            #expect(before.columns.map(\.type) == ["int", "varchar(20)", "varchar(20)", "varchar(40)", "int"]
                || before.columns.map(\.type) == ["int(11)", "varchar(20)", "varchar(20)", "varchar(40)", "int(11)"])

            try await fixture.change("a", of: table) { $0.type = "varchar(30)" }
            try await fixture.change("d", of: table) { $0.type = "bigint" }
            let after = try await fixture.design(table)
            #expect(after.columns[1].type == "varchar(30)" && after.columns[1].defaultValue == before.columns[1].defaultValue)
            try await fixture.rows("INSERT INTO \(name) (id, b) VALUES (1, 'x')")
            #expect(try await fixture.rows("SELECT a, c FROM \(name)") == [[.text("it's"), .text("xo'clock")]])
            for refused in ["it''s", "who''s"] {
                await #expect(throws: DriverError.self) {
                    try await fixture.rows("INSERT INTO \(name) (id, b) VALUES (2, '\(refused)')")
                }
            }
        }
    }
}

/// `.serialized` for the reason of `SQLServerTableAlterationTests`.
@Suite("Change of a column on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerColumnChangeTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func onlyTheEditedPartChanges(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let table = TableRef(database: "dbo", name: AlterationFixture.uniqueName("berry_change"))
        let name = "dbo.[\(table.name)]"
        try await AlterationFixture.run(AlterationFixture.config(.sqlserver, server), setup: [
            """
            CREATE TABLE \(name) (
                id INT IDENTITY(5, 2), code VARCHAR(50) COLLATE Latin1_General_BIN NOT NULL CONSTRAINT [df_\(table.name)] DEFAULT 'x',
                n VARCHAR(9) DEFAULT '7', base INT NOT NULL PRIMARY KEY DEFAULT 1, doubled AS (base * 2), few INT SPARSE)
            """,
            "INSERT INTO \(name) (code, n) VALUES ('a', 'word')",
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let before = try await fixture.design(table)
            #expect(before.columns.map(\.type)[0...2] == ["int", "varchar(50)", "varchar(9)"])

            try await fixture.change("code", of: table) { ($0.name, $0.type) = ("sku", "varchar(80)") }
            try await fixture.change("id", of: table) { $0.type = "bigint" }
            try await fixture.change("sku", of: table) { $0.defaultValue = "'y'" }
            let after = try await fixture.design(table)
            let sku = after.columns[1]
            #expect(sku.type == "varchar(80)" && !sku.isNullable && sku.defaultValue == "('y')")
            #expect(sku.definition?.collation == "Latin1_General_BIN")
            #expect(sku.definition?.defaultConstraint == "df_\(table.name)" && sku.definition?.isDefaultNamedByServer == false)
            #expect(try await fixture.rows("SELECT COLUMNPROPERTY(OBJECT_ID('\(name)'), 'id', 'IsIdentity')") == [[.int(1)]])

            // The default is dropped first here and is back after the refusal.
            await #expect(throws: DriverError.self) { try await fixture.change("n", of: table) { $0.type = "int" } }
            #expect(try await fixture.rows("SELECT n FROM \(name)") == [[.text("word")]])
            // Its key and the computed column are in the way and stay.
            await #expect(throws: DriverError.self) { try await fixture.change("base", of: table) { $0.type = "bigint" } }
            try await fixture.expectBlocked("doubled", of: table, .columnIsGenerated) { $0.type = "bigint" }
            try await fixture.expectBlocked("few", of: table, .columnHas("SPARSE")) { $0.type = "bigint" }
            #expect(try await fixture.design(table).hasSameDefinition(as: after))
        }
    }

    /// The server refuses the column alone, with a default that it named
    /// itself too, and with one that is an object of its own.
    @Test(arguments: TestServer.sqlServerFamily)
    func aColumnGoesWithItsDefault(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let table = TableRef(database: "dbo", name: AlterationFixture.uniqueName("berry_default"))
        let name = "dbo.[\(table.name)]", bound = "dbo.[\(table.name)_zero]"
        try await AlterationFixture.run(AlterationFixture.config(.sqlserver, server), setup: [
            "CREATE TABLE \(name) (id INT PRIMARY KEY, a INT CONSTRAINT [df_\(table.name)] DEFAULT 1, b INT DEFAULT 2, c INT)",
            "CREATE DEFAULT \(bound) AS 0",
            "EXEC sp_bindefault N'\(bound)', N'\(name).[c]'",
        ], cleanup: ["DROP TABLE IF EXISTS \(name)", "DROP DEFAULT IF EXISTS \(bound)"]) { fixture in
            await #expect(throws: DriverError.self) { try await fixture.rows("ALTER TABLE \(name) DROP COLUMN a") }
            try await fixture.alter(table) { design in
                design.removeColumn("a")
                design.removeColumn("b")
            }
            #expect(try await fixture.detail(table).columns.map(\.name) == ["id", "c"])
            let refused = try await #require(throws: BlockedEditsError.self) {
                try await fixture.alter(table) { $0.removeColumn("c") }
            }
            #expect(refused.edits.map(\.reason) == [.columnKept(by: "sp_bindefault")])
        }
    }
}

// MARK: - What goes with a column

extension AlterationFixture {
    /// The names of what the plan says goes with `column`, and of what keeps
    /// it, with the plan's own reason when it is refused.
    fileprivate func uses(of column: String, in table: TableRef) async throws -> (removed: [String], refused: [String]) {
        let original = try await design(table)
        var edited = original
        edited.columns.removeAll { $0.name == column }
        let plan = TableAlteration(original: original, edited: edited, driver: session.config.driver).plan
        let dependents = plan.columnUses.first?.dependents ?? []
        return (
            dependents.filter { $0.outcome == .removed }.map(\.name), dependents.filter { $0.outcome == .refused }.map(\.name)
        )
    }
}

extension PostgresColumnChangeTests {
    /// The server drops an index with a column that is only in its condition,
    /// and says nothing.
    @Test(arguments: TestServer.postgresFamily)
    func whatGoesWithAColumnIsNamedFirst(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = AlterationFixture.uniqueName("berry_uses")
        let table = TableRef(database: schema, name: "t")
        try await AlterationFixture.run(AlterationFixture.config(.postgres, server), setup: [
            "CREATE SCHEMA \(schema)",
            """
            CREATE TABLE \(schema).t (
                id int PRIMARY KEY, email text, code text, deleted_at date, starts int, ends int, seen int, base int,
                twice int GENERATED ALWAYS AS (base * 2) STORED, "from" int DEFAULT 3, label text,
                CONSTRAINT ordered CHECK (starts < ends), CONSTRAINT late CHECK ("from" > 1))
            """,
            "CREATE UNIQUE INDEX one_active ON \(schema).t (email) WHERE deleted_at IS NULL",
            "CREATE UNIQUE INDEX folded ON \(schema).t (lower(code))",
            "CREATE STATISTICS \(schema).pair ON starts, ends FROM \(schema).t",
            "CREATE VIEW \(schema).v AS SELECT seen FROM \(schema).t",
            "CREATE POLICY own ON \(schema).t USING (seen > 0)",
            "CREATE FUNCTION \(schema).trimmed(text) RETURNS text LANGUAGE sql IMMUTABLE AS 'SELECT btrim($1)'",
            // It depends on the other function besides the column.
            """
            CREATE FUNCTION \(schema).labels() RETURNS SETOF text LANGUAGE sql
            BEGIN ATOMIC SELECT \(schema).trimmed(label) FROM \(schema).t; END
            """,
            "CREATE FUNCTION \(schema).touch() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'",
            "CREATE TRIGGER touched BEFORE UPDATE OF id ON \(schema).t FOR EACH ROW EXECUTE FUNCTION \(schema).touch()",
        ], cleanup: ["DROP SCHEMA \(schema) CASCADE"]) { fixture in
            #expect(try await fixture.uses(of: "deleted_at", in: table) == (["one_active"], []))
            #expect(try await fixture.uses(of: "code", in: table) == (["folded"], []))
            #expect(try await fixture.uses(of: "starts", in: table) == (["ordered", "pair"], []))
            #expect(try await fixture.uses(of: "from", in: table) == (["late"], []))
            let seen = try await fixture.uses(of: "seen", in: table)
            #expect(seen.removed.isEmpty && seen.refused.count == 2)
            let label = try await fixture.uses(of: "label", in: table)
            #expect(label.removed.isEmpty && label.refused.count == 1)
            #expect(label.refused.first?.contains("labels()") == true)
            // As the list of routines has them, so that each is told once.
            let routines = try await fixture.design(table).dependents?.compactMap(\.routine) ?? []
            #expect(Set(routines) == [
                RoutineID(kind: .function, name: "labels()", database: schema), RoutineID(kind: .trigger, name: "touched", database: schema, table: table),
            ])
            let reading = try #require(fixture.session.connection.introspector as? any RoutineReading)
            let listed = try await reading.routines(in: .schemas([schema])).entries.map(\.id)
            #expect(Set(routines).isSubset(of: listed))
            // Before PostgreSQL 15 it would go too.
            let base = try await fixture.uses(of: "base", in: table)
            #expect(base.removed + base.refused == ["twice"])

            try await fixture.alter(table) { $0.removeColumn("deleted_at") }
            try await fixture.alter(table) { $0.removeColumn("starts") }
            let after = try await fixture.design(table)
            #expect(!after.indexes.contains { $0.name == "one_active" } && after.indexes.contains { $0.name == "folded" })
            #expect(after.dependents?.contains { $0.name == "ordered" || $0.name == "pair" } == false)
            await #expect(throws: DriverError.self) { try await fixture.alter(table) { $0.removeColumn("seen") } }
        }
    }
}

extension PostgresColumnChangeTests {
    /// Partitions and children lose the column too, with what they have of
    /// their own.
    @Test(arguments: TestServer.postgresFamily)
    func whatGoesInPartitionsAndChildrenIsNamedFirst(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = AlterationFixture.uniqueName("berry_parts")
        let setup: [String] = [
            "CREATE SCHEMA \(schema)",
            """
            CREATE TABLE \(schema).e (day date, email text, gone date, code int, CONSTRAINT late CHECK (code > 0)) PARTITION BY RANGE (day)
            """,
            "CREATE INDEX shared ON \(schema).e (code) WHERE gone IS NULL",
            "CREATE TABLE \(schema).e_1 PARTITION OF \(schema).e FOR VALUES FROM ('2025-01-01') TO ('2026-01-01')",
            // Attached with columns of its own, which become those of the parent.
            "CREATE TABLE \(schema).e_2 (code int, gone date, email text, day date, CONSTRAINT late CHECK (code > 0))",
            "ALTER TABLE \(schema).e ATTACH PARTITION \(schema).e_2 FOR VALUES FROM ('2026-01-01') TO ('2027-01-01')",
            "CREATE UNIQUE INDEX one_active ON \(schema).e_1 (day, email) WHERE gone IS NULL",
            "ALTER TABLE \(schema).e_2 ADD CONSTRAINT pair CHECK (gone > day)",
            "CREATE STATISTICS \(schema).halves ON gone, email FROM \(schema).e_2",
            "CREATE TABLE \(schema).p (a int, b int)", "CREATE TABLE \(schema).q (a int)",
            "CREATE TABLE \(schema).c () INHERITS (\(schema).p)", "CREATE TABLE \(schema).own (a int) INHERITS (\(schema).p)",
            "CREATE TABLE \(schema).two () INHERITS (\(schema).p, \(schema).q)",
            "CREATE TABLE \(schema).left_side () INHERITS (\(schema).p)", "CREATE TABLE \(schema).right_side () INHERITS (\(schema).p)",
            "CREATE TABLE \(schema).joined () INHERITS (\(schema).left_side, \(schema).right_side)",
            "CREATE TABLE \(schema).below () INHERITS (\(schema).two)",
        ]
        let indexes: [String] = ["c", "own", "two", "joined", "below"].map { "CREATE INDEX i_\($0) ON \(schema).\($0) (a)" }
        let cleanup = ["DROP SCHEMA \(schema) CASCADE"]
        try await AlterationFixture.run(AlterationFixture.config(.postgres, server), setup: setup + indexes, cleanup: cleanup) { fixture in
            func found(_ column: String, in name: String) async throws -> Set<String> {
                let table = try await fixture.design(TableRef(database: schema, name: name))
                let some = (table.dependents ?? []).filter { $0.column == column }
                #expect(some.allSatisfy { $0.outcome == .removed })
                return Set(some.map { "\($0.name) \($0.table?.split(separator: ".").last ?? "-")" })
            }
            #expect(try await found("gone", in: "e") == ["shared -", "one_active e_1", "pair e_2", "halves e_2"])
            #expect(try await found("code", in: "e") == ["shared -", "late -"])
            // `own` declares the column itself, and `two` has it from `q` too
            // and keeps it for `below`.
            #expect(try await found("a", in: "p") == ["i_c c", "i_joined joined"])

            try await fixture.alter(TableRef(database: schema, name: "e")) { $0.removeColumn("gone") }
            try await fixture.alter(TableRef(database: schema, name: "p")) { $0.removeColumn("a") }
            let left = try await fixture.rows("""
                SELECT c.relname::text FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                WHERE c.relnamespace = '\(schema)'::regnamespace ORDER BY 1
                """)
            #expect(left == [[.text("i_below")], [.text("i_own")], [.text("i_two")]])
            #expect(try await found("day", in: "e").isEmpty)
        }
    }
}

extension MySQLColumnChangeTests {
    /// A check of one column goes with it. One of two columns keeps both on
    /// MySQL, and on MariaDB until both go or when it is written at the column.
    @Test(arguments: TestServer.mysqlFamily)
    func theCheckOfOneColumnIsNamedFirst(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let name = AlterationFixture.uniqueName("berry_uses")
        let table = TableRef(database: server.database, name: name)
        try await AlterationFixture.run(AlterationFixture.config(.mysql, server), setup: [
            """
            CREATE TABLE \(name) (id int PRIMARY KEY, a int, b int, c int, CONSTRAINT \(name)_one CHECK (a > 0),
                CONSTRAINT \(name)_two CHECK (b < c)) ENGINE = InnoDB
            """,
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let isMariaDB = try await fixture.rows("SELECT VERSION()").first?.first?.displayString?.contains("MariaDB") == true
            // MySQL refuses a check at a column that uses another one
            // (https://github.com/mysql/mysql-server/blob/mysql-8.4.0/mysql-test/r/check_constraints.result).
            let check: String = isMariaDB ? "CHECK (id < d)" : ", ADD CONSTRAINT \(name)_three CHECK (id < d)"
            try await fixture.rows("ALTER TABLE \(name) ADD COLUMN d int \(check)")
            #expect(try await fixture.uses(of: "a", in: table) == (["\(name)_one"], []))
            #expect(try await fixture.uses(of: "b", in: table) == ([], ["\(name)_two"]))
            await #expect(throws: DriverError.self) { try await fixture.alter(table) { $0.removeColumn("b") } }
            try await fixture.alter(table) { $0.removeColumn("a") }
            func checks() async throws -> Set<String> {
                Set(try await fixture.design(table).dependents?.filter { $0.kind == .constraint }.map(\.name) ?? [])
            }
            let ofD = try await fixture.uses(of: "d", in: table)
            guard isMariaDB else {
                #expect(try await checks().count == 2 && ofD.removed.isEmpty && ofD.refused.count == 1)
                for names in [["d"], ["b", "c"]] {
                    await #expect(throws: DriverError.self) {
                        try await fixture.alter(table) { design in for name in names { design.removeColumn(name) } }
                    }
                }
                #expect(try await checks().count == 2)
                return
            }
            #expect(try await checks() == ["d", "\(name)_two"])
            #expect(ofD.removed == ["d"] && ofD.refused.isEmpty)
            #expect(try await fixture.uses(of: "id", in: table) == ([], ["d"]))
            try await fixture.alter(table) { $0.removeColumn("d") }
            #expect(try await checks() == ["\(name)_two"])
            let original = try await fixture.design(table)
            var edited = original
            edited.removeColumn("b")
            edited.removeColumn("c")
            let alteration = TableAlteration(original: original, edited: edited, driver: .mysql)
            #expect(alteration.plan.columnUses.flatMap { $0.dependents ?? [] }.map(\.outcome) == [.removed, .removed])
            try await alteration.apply(on: fixture.session)
            #expect(try await checks().isEmpty)
        }
    }
}

// MARK: - Changes of a foreign key

extension AlterationFixture {
    fileprivate func keys(_ table: TableRef) async throws -> [ForeignKeyConstraint] {
        try await session.connection.introspector.foreignKeyConstraints(.from([table]))
    }

    /// `child` has the key `name` on two columns to `parent`, whose key is
    /// (`tenant`, `id`), and a row that breaks a key from `id` to `parent.id`.
    fileprivate func expectKeyChanges(_ name: String, child: TableRef, isUndone: Bool) async throws {
        try await alter(child) { $0.foreignKeys[0].onDelete = .noAction }
        let changed = try #require(try await keys(child).first)
        #expect(changed.name == name && changed.onDelete != .cascade)
        #expect(changed.pairs.map(\.column) == ["tenant", "parent"])
        #expect(changed.pairs.map(\.referencedColumn) == ["tenant", "id"])

        let refused = try await #require(throws: (any Error).self) {
            try await alter(child) { $0.foreignKeys[0].pairs[1].column = "stray" }
        }
        if isUndone {
            #expect(!(refused is PartialApplyError))
            #expect(try await keys(child) == [changed])
        } else {
            let partial = try #require(refused as? PartialApplyError)
            #expect(try await keys(child).isEmpty)
            #expect(partial.applied.count == 1 && partial.restoring.count == 1)
            for sql in partial.restoring { try await rows(sql) }
            #expect(try await keys(child) == [changed])
        }

        try await alter(child) { design in
            design.foreignKeys = []
            design.columns.removeAll { $0.name == "stray" }
        }
        #expect(try await keys(child).isEmpty)
    }
}

extension PostgresColumnChangeTests {
    @Test(arguments: TestServer.postgresFamily)
    func aKeyIsReplacedAndRemoved(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = AlterationFixture.uniqueName("berry_keys")
        try await AlterationFixture.run(AlterationFixture.config(.postgres, server), setup: [
            "CREATE SCHEMA \(schema)",
            "CREATE TABLE \(schema).p (tenant int, id int, PRIMARY KEY (tenant, id))", "INSERT INTO \(schema).p VALUES (1, 2)",
            """
            CREATE TABLE \(schema).c (id int PRIMARY KEY, tenant int, parent int, stray int, CONSTRAINT "Fk 1" FOREIGN KEY (tenant, parent)
                REFERENCES \(schema).p (tenant, id) MATCH FULL ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED)
            """,
            "INSERT INTO \(schema).c VALUES (1, 1, 2, 9)",
        ], cleanup: ["DROP SCHEMA \(schema) CASCADE"]) { fixture in
            let child = TableRef(database: schema, name: "c")
            #expect(try await fixture.keys(child).map(\.match) == ["MATCH FULL"])
            try await fixture.alter(child) { $0.foreignKeys[0].onUpdate = .cascade }
            let key = try #require(try await fixture.keys(child).first)
            #expect(key.match == "MATCH FULL" && key.attributes == "DEFERRABLE INITIALLY DEFERRED" && key.onDelete == .cascade)
            try await fixture.rows(#"COMMENT ON CONSTRAINT "Fk 1" ON \#(schema).c IS 'why'"#)
            let refused = try await #require(throws: BlockedEditsError.self) {
                try await fixture.alter(child) { $0.foreignKeys[0].onUpdate = .noAction }
            }
            #expect(refused.edits.map(\.reason) == [.foreignKeyHas("COMMENT")])
            try await fixture.rows(#"COMMENT ON CONSTRAINT "Fk 1" ON \#(schema).c IS NULL"#)
            try await fixture.expectKeyChanges("Fk 1", child: child, isUndone: true)
        }
    }
}

extension MySQLColumnChangeTests {
    @Test(arguments: TestServer.mysqlFamily)
    func aKeyIsReplacedAndRemoved(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let name = AlterationFixture.uniqueName("berry_keys")
        try await AlterationFixture.run(AlterationFixture.config(.mysql, server), setup: [
            "CREATE TABLE \(name)_p (tenant int, id int, PRIMARY KEY (tenant, id)) ENGINE = InnoDB",
            "INSERT INTO \(name)_p VALUES (1, 2)",
            """
            CREATE TABLE \(name) (id int PRIMARY KEY, tenant int, parent int, stray int, CONSTRAINT \(name)_fk FOREIGN KEY (tenant, parent)
                REFERENCES \(name)_p (tenant, id) ON DELETE CASCADE) ENGINE = InnoDB
            """,
            "INSERT INTO \(name) VALUES (1, 1, 2, 9)",
        ], cleanup: ["DROP TABLE IF EXISTS \(name)", "DROP TABLE IF EXISTS \(name)_p"]) { fixture in
            try await fixture.expectKeyChanges("\(name)_fk", child: TableRef(database: server.database, name: name), isUndone: false)
        }
    }
}

extension SQLServerColumnChangeTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func aKeyIsReplacedAndRemoved(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let name = AlterationFixture.uniqueName("berry_keys")
        try await AlterationFixture.run(AlterationFixture.config(.sqlserver, server), setup: [
            "CREATE TABLE dbo.\(name)_p (tenant int, id int, PRIMARY KEY (tenant, id))", "INSERT INTO dbo.\(name)_p VALUES (1, 2)",
            """
            CREATE TABLE dbo.\(name) (id int PRIMARY KEY, tenant int, parent int, stray int, CONSTRAINT [\(name) fk] FOREIGN KEY (tenant, parent)
                REFERENCES dbo.\(name)_p (tenant, id) ON DELETE CASCADE)
            """,
            "INSERT INTO dbo.\(name) VALUES (1, 1, 2, 9)",
        ], cleanup: ["DROP TABLE IF EXISTS dbo.\(name)", "DROP TABLE IF EXISTS dbo.\(name)_p"]) { fixture in
            let child = TableRef(database: "dbo", name: name)
            let property = "@name = N'MS_Description', @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', "
                + "@level1name = N'\(name)', @level2type = N'CONSTRAINT', @level2name = N'\(name) fk'"
            try await fixture.rows("EXEC sys.sp_addextendedproperty @value = N'why', \(property)")
            let described = try await #require(throws: BlockedEditsError.self) {
                try await fixture.alter(child) { $0.foreignKeys[0].onDelete = .noAction }
            }
            #expect(described.edits.map(\.reason) == [.foreignKeyHas("MS_Description")])
            try await fixture.rows("EXEC sys.sp_dropextendedproperty \(property)")
            try await fixture.expectKeyChanges("\(name) fk", child: child, isUndone: true)
            // The server never calls such a key checked, so it is not changed.
            try await fixture.rows("ALTER TABLE dbo.\(name) ADD FOREIGN KEY (tenant, parent) REFERENCES dbo.\(name)_p (tenant, id) NOT FOR REPLICATION")
            let refused = try await #require(throws: BlockedEditsError.self) {
                try await fixture.alter(child) { $0.foreignKeys[0].onDelete = .cascade }
            }
            #expect(refused.edits.map(\.reason) == [.foreignKeyHas("NOT VALID")])
        }
    }
}

// MARK: - Several tables

extension AlterationFixture {
    /// `usr` with a row, an index and a key from `orders`; then in one go
    /// `usr` becomes `users`, `orders` gets a column, and two new tables refer
    /// to each other and to `users`. At the end one of them goes again. All
    /// names begin with `prefix`.
    fileprivate func expectDesignIsApplied(prefix: String, database: String?, integer: String, isUndone: Bool) async throws {
        func ref(_ name: String) -> TableRef { TableRef(database: database, name: prefix + name) }
        let usr = try await design(ref("usr")), orders = try await design(ref("orders"))
        func new(_ name: String, _ keys: [(String, String)]) -> TableDesign {
            TableDesign(
                name: prefix + name, database: database,
                columns: [ColumnDesign(name: "id", type: integer, isNullable: false, isPrimaryKey: true)]
                    + keys.map { ColumnDesign(name: $0.0, type: integer) },
                foreignKeys: keys.map { ForeignKeyDesign(column: $0.0, referencedTable: prefix + $0.1, referencedColumn: "id") }
            )
        }
        var users = usr, edited = orders
        users.name = prefix + "users"
        edited.columns.append(ColumnDesign(name: "team_id", type: integer))
        edited.foreignKeys.append(ForeignKeyDesign(column: "team_id", referencedTable: prefix + "teams", referencedColumn: "id"))
        let driver = session.config.driver
        func alteration(_ tables: [TableDesign]) -> TableAlteration {
            TableAlteration(original: SchemaDesign(tables: [usr, orders]), edited: SchemaDesign(tables: tables), driver: driver)
        }
        let teams = new("teams", [("owner_id", "members"), ("user_id", "usr")])
        let members = new("members", [("team_id", "teams"), ("boss_id", "members")])

        // The last table names a type that does not exist.
        var broken = new("broken", [])
        broken.columns.append(ColumnDesign(name: "x", type: "berry_no_such_type"))
        let failure = try await #require(throws: (any Error).self) {
            try await alteration([users, orders, broken]).apply(on: session)
        }
        if isUndone {
            #expect(!(failure is PartialApplyError))
            #expect(try await design(ref("usr")).hasSameDefinition(as: usr))
        } else {
            let partial = try #require(failure as? PartialApplyError)
            #expect(partial.applied.count == 1 && partial.failedStatement.contains("broken"))
            try await rows("ALTER TABLE `\(prefix)users` RENAME TO `\(prefix)usr`")
        }

        try await alteration([users, edited, teams, members]).apply(on: session)
        let after = try await design(ref("orders"))
        #expect(Set(after.foreignKeys.map(\.referencedTable)) == [prefix + "users", prefix + "teams"])
        let renamed = try await design(ref("users"))
        #expect(renamed.indexes.contains { $0.name == prefix + "i" })
        let name = session.dialect.qualifiedName(of: ref("users"))
        #expect(try await rows("SELECT name FROM \(name)") == [[.text("a")]])
        #expect(try await design(ref("members")).foreignKeys.count == 2)
        #expect(try await design(ref("teams")).foreignKeys.count == 2)

        // `usr` is gone and `orders` differs, so nothing of the next one runs.
        let refused = try await #require(throws: (any Error).self) {
            try await alteration([users, edited, new("late", [])]).apply(on: session)
        }
        #expect(refused is TableChangedError || refused is DriverError)

        // A table goes, with the keys to it that the others have.
        var found: [TableDesign] = []
        for name in ["users", "orders", "teams", "members"] { found.append(try await design(ref(name))) }
        let all = SchemaDesign(tables: found)
        let without = all.removing(table: found[2].id, of: all)
        try await TableAlteration(original: all, edited: without, driver: driver).apply(on: session)
        #expect(try await design(ref("orders")).foreignKeys.map(\.referencedTable) == [prefix + "users"])
        #expect(try await design(ref("members")).foreignKeys.map(\.referencedTable) == [prefix + "members"])
        let known = Set(try await session.connection.introspector.objects(in: database).map(\.name))
        #expect(known.contains(prefix + "users"))
        #expect(!known.contains(prefix + "late") && !known.contains(prefix + "teams"))
    }

    /// The tables `expectDesignIsApplied` starts with.
    static func designSetup(_ name: (String) -> String, prefix: String, integer: String, options: String = "") -> [String] {
        [
            "CREATE TABLE \(name("usr")) (id \(integer) PRIMARY KEY, name varchar(9))\(options)",
            "CREATE INDEX \(prefix)i ON \(name("usr")) (name)", "INSERT INTO \(name("usr")) VALUES (1, 'a')",
            "CREATE TABLE \(name("orders")) (id \(integer) PRIMARY KEY, usr_id \(integer), FOREIGN KEY (usr_id) REFERENCES \(name("usr")) (id))\(options)",
        ]
    }
}

extension PostgresColumnChangeTests {
    @Test(arguments: TestServer.postgresFamily)
    func aDesignOfSeveralTablesIsAppliedAtOnce(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = AlterationFixture.uniqueName("berry_design")
        try await AlterationFixture.run(
            AlterationFixture.config(.postgres, server),
            setup: ["CREATE SCHEMA \(schema)"] + AlterationFixture.designSetup({ "\(schema).x_\($0)" }, prefix: "x_", integer: "int"),
            cleanup: ["DROP SCHEMA \(schema) CASCADE"]
        ) { fixture in
            try await fixture.expectDesignIsApplied(prefix: "x_", database: schema, integer: "int", isUndone: true)
        }
    }
}

extension MySQLColumnChangeTests {
    @Test(arguments: TestServer.mysqlFamily)
    func aDesignOfSeveralTablesIsAppliedAtOnce(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let prefix = AlterationFixture.uniqueName("berry_design") + "_"
        let made = ["orders", "members", "teams", "users", "usr", "broken", "late"].map { "DROP TABLE IF EXISTS \(prefix)\($0)" }
        try await AlterationFixture.run(
            AlterationFixture.config(.mysql, server),
            setup: AlterationFixture.designSetup({ prefix + $0 }, prefix: prefix, integer: "int", options: " ENGINE = InnoDB"),
            cleanup: ["SET foreign_key_checks = 0"] + made
        ) { fixture in
            try await fixture.expectDesignIsApplied(prefix: prefix, database: server.database, integer: "int", isUndone: false)
        }
    }
}

extension SQLServerColumnChangeTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func aDesignOfSeveralTablesIsAppliedAtOnce(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let schema = AlterationFixture.uniqueName("berry_design")
        let tables = ["x_orders", "x_members", "x_teams", "x_users", "x_usr", "x_broken", "x_late"].map { "[\(schema)].[\($0)]" }
        // A circle of keys goes before its tables.
        let keys = """
            DECLARE @sql nvarchar(max) = N'';
            SELECT @sql += N'ALTER TABLE [\(schema)].' + QUOTENAME(OBJECT_NAME(parent_object_id)) + N' DROP CONSTRAINT ' + QUOTENAME(name) + N';'
            FROM sys.foreign_keys WHERE schema_id = SCHEMA_ID('\(schema)');
            EXEC (@sql);
            """
        try await AlterationFixture.run(
            AlterationFixture.config(.sqlserver, server),
            setup: ["CREATE SCHEMA [\(schema)]"]
                + AlterationFixture.designSetup({ "[\(schema)].x_\($0)" }, prefix: "x_", integer: "int"),
            cleanup: [keys] + tables.map { "DROP TABLE IF EXISTS \($0)" } + ["DROP SCHEMA [\(schema)]"]
        ) { fixture in
            try await fixture.expectDesignIsApplied(prefix: "x_", database: schema, integer: "int", isUndone: true)
        }
    }
}

// MARK: - New names of columns that other tables refer to

extension AlterationFixture {
    /// In one go `p.id` becomes `uid`, the key from `c` gets another action,
    /// and a new table `n` refers to the column by the name it had. Without
    /// the new name in both keys the server refuses the last statements, when
    /// MySQL has already dropped the old key.
    fileprivate func expectKeysFollowARenamedColumn(prefix: String, database: String?) async throws {
        func ref(_ name: String) -> TableRef { TableRef(database: database, name: prefix + name) }
        let parent = try await design(ref("p")), child = try await design(ref("c"))
        var renamed = parent, edited = child
        try renamed.rename(column: "id", to: "uid")
        edited.foreignKeys[0].onDelete = .cascade
        let new = TableDesign(
            name: prefix + "n", database: database,
            columns: [
                ColumnDesign(name: "id", type: "int", isNullable: false, isPrimaryKey: true), ColumnDesign(name: "p_id", type: "int"),
            ],
            foreignKeys: [ForeignKeyDesign(column: "p_id", referencedTable: prefix + "p", referencedColumn: "id")]
        )
        try await TableAlteration(
            original: SchemaDesign(tables: [parent, child]), edited: SchemaDesign(tables: [renamed, edited, new]),
            driver: session.config.driver
        ).apply(on: session)
        for name in ["c", "n"] {
            let key = try #require(try await keys(ref(name)).first)
            #expect(key.target.name == prefix + "p")
            #expect(key.pairs.map(\.referencedColumn) == ["uid"])
        }
        #expect(try await keys(ref("c")).first?.onDelete == .cascade)
    }
}

extension PostgresColumnChangeTests {
    @Test(arguments: TestServer.postgresFamily)
    func keysFollowARenamedColumn(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = AlterationFixture.uniqueName("berry_parent")
        try await AlterationFixture.run(AlterationFixture.config(.postgres, server), setup: [
            "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).p (id int PRIMARY KEY)",
            "CREATE TABLE \(schema).c (id int PRIMARY KEY, p_id int, CONSTRAINT k FOREIGN KEY (p_id) REFERENCES \(schema).p (id))",
        ], cleanup: ["DROP SCHEMA \(schema) CASCADE"]) { fixture in
            try await fixture.expectKeysFollowARenamedColumn(prefix: "", database: schema)
        }
    }
}

extension MySQLColumnChangeTests {
    @Test(arguments: TestServer.mysqlFamily)
    func keysFollowARenamedColumn(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let prefix = AlterationFixture.uniqueName("berry_parent") + "_"
        try await AlterationFixture.run(AlterationFixture.config(.mysql, server), setup: [
            "CREATE TABLE \(prefix)p (id int PRIMARY KEY) ENGINE = InnoDB",
            """
            CREATE TABLE \(prefix)c (id int PRIMARY KEY, p_id int, CONSTRAINT \(prefix)k FOREIGN KEY (p_id) REFERENCES \(prefix)p (id))
                ENGINE = InnoDB
            """,
        ], cleanup: ["n", "c", "p"].map { "DROP TABLE IF EXISTS \(prefix)\($0)" }) { fixture in
            try await fixture.expectKeysFollowARenamedColumn(prefix: prefix, database: server.database)
        }
    }
}

// MARK: - What an index has beyond its columns

extension AlterationFixture {
    /// Another column in one of `indexes` is refused, naming what the index
    /// would lose, and `plain` takes one.
    fileprivate func expectIndexesStay(_ indexes: [String: [String]], plain: String, of table: TableRef) async throws {
        func add(to name: String) async throws {
            try await alter(table) { design in
                let index = try #require(design.indexes.firstIndex { $0.name == name })
                design.indexes[index].columns.append("extra")
            }
        }
        for name in indexes.keys.sorted() {
            let error = try await #require(throws: BlockedEditsError.self, "\(name)") { try await add(to: name) }
            #expect(error.edits.map(\.reason) == [.indexHas(indexes[name] ?? [])])
        }
        try await add(to: plain)
        #expect(try await detail(table).indexes.first { $0.name == plain }?.columns.last == "extra")
    }
}

extension PostgresColumnChangeTests {
    @Test(arguments: TestServer.postgresFamily)
    func anIndexIsNotBuiltAgainWithoutItsProperties(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = AlterationFixture.uniqueName("berry_index")
        let table = "\(schema).t"
        try await AlterationFixture.run(AlterationFixture.config(.postgres, server), setup: [
            "CREATE SCHEMA \(schema)", "CREATE TABLE \(table) (a int NOT NULL, b int, extra int)",
            "CREATE UNIQUE INDEX i_nulls ON \(table) (a, b) NULLS NOT DISTINCT",
            "CREATE UNIQUE INDEX i_replica ON \(table) (a)", "ALTER TABLE \(table) REPLICA IDENTITY USING INDEX i_replica",
            "CREATE INDEX i_cluster ON \(table) (b)", "ALTER TABLE \(table) CLUSTER ON i_cluster",
            "CREATE INDEX i_fill ON \(table) (b) WITH (fillfactor = 70)",
            "CREATE INDEX i_comment ON \(table) (b)", "COMMENT ON INDEX \(schema).i_comment IS 'why'",
            "CREATE INDEX i_filter ON \(table) (b DESC) WHERE a > 0", "CREATE INDEX i_plain ON \(table) (b, a)",
        ], cleanup: ["DROP SCHEMA \(schema) CASCADE"]) { fixture in
            try await fixture.expectIndexesStay([
                "i_nulls": ["NULLS NOT DISTINCT"], "i_replica": ["REPLICA IDENTITY"], "i_cluster": ["CLUSTER"],
                "i_fill": ["WITH (fillfactor=70)"], "i_comment": ["COMMENT"], "i_filter": ["DESC", "WHERE (a > 0)"],
            ], plain: "i_plain", of: TableRef(database: schema, name: "t"))
        }
    }
}

extension MySQLColumnChangeTests {
    @Test(arguments: TestServer.mysqlFamily)
    func anIndexIsNotBuiltAgainWithoutItsProperties(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let name = AlterationFixture.uniqueName("berry_index")
        try await AlterationFixture.run(AlterationFixture.config(.mysql, server), setup: [
            """
            CREATE TABLE \(name) (
                id int PRIMARY KEY, a varchar(20), b int, extra int, INDEX i_comment (b) COMMENT 'why (b)', INDEX i_prefix (a(3)),
                INDEX i_down (b DESC), INDEX i_block (b) KEY_BLOCK_SIZE = 4, FULLTEXT INDEX i_words (a), UNIQUE INDEX i_plain (b, a)
            ) ENGINE = InnoDB
            """,
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let isMariaDB = try await fixture.rows("SELECT VERSION() LIKE '%MariaDB%'") == [[.int(1)]]
            let unused = isMariaDB ? "IGNORED" : "INVISIBLE"
            try await fixture.rows("CREATE INDEX i_unused ON \(name) (b) \(unused)")
            var kept = [
                "i_comment": ["COMMENT 'why (b)'"], "i_prefix": ["(3)"], "i_down": ["DESC"], "i_words": ["FULLTEXT"], "i_unused": [unused],
            ]
            // InnoDB of MySQL has a block size for the whole table only
            // (https://dev.mysql.com/doc/refman/8.4/en/create-index.html).
            let text = try await fixture.rows("SHOW CREATE TABLE \(name)")
            #expect("\(text)".contains("KEY_BLOCK_SIZE=4") == isMariaDB)
            if isMariaDB { kept["i_block"] = ["KEY_BLOCK_SIZE=4"] }
            try await fixture.expectIndexesStay(
                kept, plain: "i_plain", of: TableRef(database: server.database, name: name)
            )
        }
    }
}

extension SQLServerColumnChangeTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func anIndexIsNotBuiltAgainWithoutItsProperties(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let name = AlterationFixture.uniqueName("berry_index")
        let table = "dbo.\(name)"
        try await AlterationFixture.run(AlterationFixture.config(.sqlserver, server), setup: [
            "CREATE TABLE \(table) (id int PRIMARY KEY, a int, b int, extra int)",
            "CREATE PARTITION FUNCTION \(name)_f (int) AS RANGE FOR VALUES (10)",
            "CREATE PARTITION SCHEME \(name)_s AS PARTITION \(name)_f ALL TO ([PRIMARY])",
            "CREATE UNIQUE INDEX i_ignore ON \(table) (a) WITH (IGNORE_DUP_KEY = ON)",
            "CREATE INDEX i_fill ON \(table) (a) WITH (FILLFACTOR = 70, DATA_COMPRESSION = PAGE)",
            "CREATE INDEX i_statistics ON \(table) (a) WITH (STATISTICS_NORECOMPUTE = ON, OPTIMIZE_FOR_SEQUENTIAL_KEY = ON)",
            "CREATE INDEX i_place ON \(table) (a) ON \(name)_s (a)", "CREATE INDEX i_comment ON \(table) (a)",
            "EXEC sp_addextendedproperty 'MS_Description', 'why', 'SCHEMA', 'dbo', 'TABLE', '\(name)', 'INDEX', 'i_comment'",
            "CREATE INDEX i_off ON \(table) (a)", "ALTER INDEX i_off ON \(table) DISABLE",
            "CREATE INDEX i_filter ON \(table) (a DESC) INCLUDE (b) WHERE a > 0", "CREATE INDEX i_plain ON \(table) (a, b)",
        ], cleanup: [
            "DROP TABLE IF EXISTS \(table)", "DROP PARTITION SCHEME \(name)_s", "DROP PARTITION FUNCTION \(name)_f",
        ]) { fixture in
            try await fixture.expectIndexesStay([
                "i_ignore": ["IGNORE_DUP_KEY = ON"], "i_fill": ["FILLFACTOR = 70", "DATA_COMPRESSION = PAGE"],
                "i_statistics": ["STATISTICS_NORECOMPUTE = ON", "OPTIMIZE_FOR_SEQUENTIAL_KEY = ON"],
                "i_place": ["ON \(name)_s"], "i_comment": ["MS_Description"], "i_off": ["INVALID"],
                "i_filter": ["DESC", "INCLUDE (b)", "WHERE ([a]>(0))"],
            ], plain: "i_plain", of: TableRef(database: "dbo", name: name))
        }
    }
}
