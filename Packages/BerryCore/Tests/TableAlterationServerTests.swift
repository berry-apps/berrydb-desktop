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
private struct AlterationFixture: Sendable {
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
        let original = TableDesign(detail: try await detail(table))
        var edited = original
        try edit(&edited)
        try await TableAlteration(original: original, edited: edited, driver: session.config.driver).apply(on: session)
    }

    static func uniqueName(_ prefix: String) -> String {
        "\(prefix)_\(UUID().uuidString.prefix(8).lowercased())"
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

private func config(_ driver: DriverID, _ server: TestServer) -> ConnectionConfig {
    ConnectionConfig(
        driver: driver, name: server.label, host: server.host, port: server.port,
        username: server.username, password: server.password, database: server.database
    )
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
            config(.postgres, server), setup: setup,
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

    /// `code` has the index of a UNIQUE constraint, which DROP INDEX
    /// refuses, and `customer_id` a foreign key. Both go with their column,
    /// and so does `idx_a`, whose name another index then takes.
    @Test(arguments: TestServer.postgresFamily)
    func constraintsGoWithTheirColumn(server: TestServer) async throws {
        try await withTwoSchemas(server) { fixture, _, sales in
            try await fixture.rows("CREATE INDEX idx_note ON \(sales.database ?? "").orders (note)")
            let unique = try #require(try await fixture.detail(sales).indexes.first { $0.columns == ["code"] }).name
            await #expect(throws: DriverError.self) {
                try await fixture.alter(sales) { $0.removeIndex(unique) }
            }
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
            config(.mysql, server),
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
            config(.sqlserver, server),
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

@Suite("Table alteration on libSQL", .serialized, .enabled(if: LibSQLTestServer.libsql != nil))
struct LibSQLTableAlterationTests {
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
