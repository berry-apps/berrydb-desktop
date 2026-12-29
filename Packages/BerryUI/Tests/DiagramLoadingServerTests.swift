import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryUI

/// Diagrams read from a real server, on the connection the app opens for them.
@MainActor
private struct DiagramOnServer {
    let session: Session
    let reader: DiagramReader

    static func with(
        _ driver: any DatabaseDriver.Type, _ server: TestServer, setUp: [String], tearDown: [String],
        _ body: (DiagramOnServer) async throws -> Void
    ) async throws {
        let config = ConnectionConfig(
            driver: driver.id, name: "diagram", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        )
        try await with(driver, config, setUp: setUp, tearDown: tearDown, body)
    }

    static func with(
        _ driver: any DatabaseDriver.Type, _ config: ConnectionConfig, setUp: [String], tearDown: [String],
        _ body: (DiagramOnServer) async throws -> Void
    ) async throws {
        DriverRegistry.register(driver)
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let connections = MetadataConnections(purpose: .diagram)
        // Held until everything is dropped.
        var failure: (any Error)?
        do {
            for sql in setUp { try await run(sql, on: session.connection) }
            try await body(DiagramOnServer(session: session, reader: DiagramReader(connections: connections)))
        } catch {
            failure = error
        }
        // A database that a connection is in cannot be dropped.
        await connections.closeAll()
        for sql in tearDown { _ = try? await run(sql, on: session.connection) }
        await manager.close(session.id)
        if let failure { throw failure }
    }

    @discardableResult
    static func run(_ sql: String, on connection: any DriverConnection) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    func reading(of name: String, schema: String?, catalog: String? = nil) async throws -> DiagramReading {
        let reading = try await reading(.table(SchemaObject(kind: .table, name: name, database: schema, catalog: catalog)))
        #expect(reading.model.tables.allSatisfy { $0.state == .loaded })
        return reading
    }

    func reading(_ subject: DiagramSubject) async throws -> DiagramReading {
        let loader = DiagramLoader(subject, session: session, reader: reader)
        let (ended, end) = AsyncStream.makeStream(of: DiagramReading.self)
        loader.onEnd = { end.yield($0) }
        loader.start()
        let reading = try #require(try await within { await ended.first { _ in true } })
        #expect(reading.interruption == nil)
        return reading
    }

    /// What an SQL file of the diagram has, read on the diagram's connection.
    func statements(making tables: [TableRef], catalog: String? = nil) async throws -> String {
        let subject = DiagramSubject.schema(tables.first?.database, name: "", catalog: catalog)
        return try await DiagramLoader(subject, session: session, reader: reader).statements(making: tables)().sql
    }

    /// Reads the path between two tables, and runs its join.
    func checkJoin(from start: TableRef, to end: TableRef, catalog: String? = nil, keyCount: Int) async throws {
        let subject = DiagramSubject.schema(start.database, name: "", catalog: catalog)
        let loader = DiagramLoader(subject, session: session, reader: reader)
        let paths = try DiagramPaths(from: start, to: end, in: try await loader.keys(around: [start, end]))
        #expect(paths.paths.map(\.count) == [keyCount])
        let join = try #require(paths.paths.first.flatMap { DiagramPaths.join($0, from: start, dialect: loader.dialect) })
        try await Self.run(join, on: session.connection)
    }
}

/// 600 tables: three areas that keys join, a family without keys, and tables
/// that have nothing in common.
private enum LargeSchema {
    static func statements(in schema: String) -> [String] {
        ["customer", "catalog", "billing"].flatMap { area in
            (0..<150).map { index in
                let parent = index > 0 ? "\(area)_\((index - 1) / 10)" : area == "customer" ? nil : "customer_0"
                let key = parent.map { ", FOREIGN KEY (parent_id) REFERENCES \(schema).\($0) (id)" } ?? ""
                return "CREATE TABLE \(schema).\(area)_\(index) (id INT PRIMARY KEY, parent_id INT\(key))"
            }
        } + ((0..<100).map { "log_\($0)" } + (0..<50).map { "x\($0)" }).map { "CREATE TABLE \(schema).\($0) (id INT PRIMARY KEY)" }
    }

    @MainActor
    static func check(_ schema: String, on server: DiagramOnServer) async throws {
        let overview = try await server.reading(.schema(schema, name: schema, catalog: nil))
        #expect(overview.tablesToChoose.count == 600)
        #expect(overview.names == ["billing_* · 150 tables", "catalog_* · 150 tables", "customer_* · 150 tables", "log_* · 100 tables", "Other tables · 50 tables"])
        #expect(overview.model.relationships.map(\.keyCount) == [.init(there: 1), .init(there: 1)])
        let billing = try #require(overview.model.tables.first.flatMap { overview.groups[$0.id] })
        let group = try await server.reading(.group(billing.tables, name: "billing_*", schema: schema, catalog: nil))
        #expect(group.model.tables.count == 150 && group.model.tables.allSatisfy { $0.state == .loaded && $0.columns.count == 2 })
        // One key of the 150 leads to a table of another group.
        #expect(group.lines.count == 150 && group.lines.filter { $0.hasSuffix("> customer_0") } == ["billing_0 > customer_0"])
    }
}

extension DiagramReading {
    fileprivate var names: [String] { model.tables.map(\.ref.name) }
    fileprivate var lines: [String] {
        model.relationships.map { "\($0.constraint.source.name) > \($0.constraint.target.name)" }.sorted()
    }
}

@MainActor
@Suite("Diagram loading on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct DiagramLoadingPostgresTests {
    /// PostgreSQL lists the key of `notes` twice: to the partition under a
    /// name it made up, and to the whole table.
    @Test(arguments: TestServer.postgresFamily)
    func aPartitionShowsTheKeyToTheWholeTable(server: TestServer) async throws {
        let schema = "berry_diagram_\(UUID().uuidString.prefix(8).lowercased())"
        try await DiagramOnServer.with(
            PostgresDriver.self, server,
            setUp: [
                "CREATE SCHEMA \(schema)",
                "CREATE TABLE \(schema).events (id int, year int, PRIMARY KEY (id, year)) PARTITION BY LIST (year)",
                "CREATE TABLE \(schema).events_2026 PARTITION OF \(schema).events FOR VALUES IN (2026)",
                """
                CREATE TABLE \(schema).notes (id int PRIMARY KEY, event_id int, event_year int,
                FOREIGN KEY (event_id, event_year) REFERENCES \(schema).events (id, year))
                """,
            ],
            tearDown: ["DROP SCHEMA \(schema) CASCADE"]
        ) { server in
            let partition = try await server.reading(of: "events_2026", schema: schema)
            #expect(partition.names == ["events_2026", "notes", "events"])
            #expect(partition.lines == ["notes > events"])
            #expect(partition.partitionedRoot == "events")

            let whole = try await server.reading(of: "events", schema: schema)
            #expect(whole.names == ["events", "notes"])
            #expect(whole.lines == ["notes > events"])
            #expect(whole.partitionedRoot == nil)
            // A key of two columns.
            try await server.checkJoin(from: TableRef(database: schema, name: "notes"), to: TableRef(database: schema, name: "events"), keyCount: 1)

            let named = "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'BerryDB diagram' AND datname = current_database()"
            let count = try await DiagramOnServer.run(named, on: server.session.connection)
            #expect(count.first?.first != .int(0))
        }
    }

    /// Without partitions, and without the tables of another schema.
    @Test(arguments: TestServer.postgresFamily)
    func aWholeSchemaIsRead(server: TestServer) async throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let (schema, other) = ("berry_diagram_\(suffix)", "berry_diagram_other_\(suffix)")
        try await DiagramOnServer.with(
            PostgresDriver.self, server,
            setUp: [
                "CREATE SCHEMA \(schema)", "CREATE SCHEMA \(other)",
                "CREATE TABLE \(other).regions (id int PRIMARY KEY)",
                "CREATE TABLE \(schema).customers (id int PRIMARY KEY, region_id int REFERENCES \(other).regions (id))",
                "CREATE TABLE \(schema).orders (id int PRIMARY KEY, customer_id int REFERENCES \(schema).customers (id))",
                "CREATE TABLE \(schema).events (id int, year int, PRIMARY KEY (id, year)) PARTITION BY LIST (year)",
                "CREATE TABLE \(schema).events_2026 PARTITION OF \(schema).events FOR VALUES IN (2026)",
                "CREATE VIEW \(schema).recent AS SELECT id FROM \(schema).orders",
            ],
            tearDown: ["DROP SCHEMA \(schema) CASCADE", "DROP SCHEMA \(other) CASCADE"]
        ) { server in
            let reading = try await server.reading(.schema(schema, name: schema, catalog: nil))
            #expect(reading.names == ["customers", "events", "orders"])
            #expect(reading.lines == ["customers > regions", "orders > customers"])
            #expect(reading.model.tables.allSatisfy { $0.state == .loaded })
            try await server.checkJoin(from: TableRef(database: other, name: "regions"), to: TableRef(database: schema, name: "orders"), keyCount: 2)
            #expect(try await server.statements(making: reading.model.tables.map(\.ref)).contains("customer_id"))
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aLargeSchemaIsReadAsGroups(server: TestServer) async throws {
        let schema = "berry_diagram_\(UUID().uuidString.prefix(8).lowercased())"
        try await DiagramOnServer.with(
            PostgresDriver.self, server, setUp: ["CREATE SCHEMA \(schema)"] + LargeSchema.statements(in: schema),
            tearDown: ["DROP SCHEMA \(schema) CASCADE"]
        ) { try await LargeSchema.check(schema, on: $0) }
    }
}

@MainActor
@Suite("Diagram loading on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct DiagramLoadingSQLServerTests {
    /// The tables have the same names, and the session stays in a third
    /// database.
    @Test(arguments: TestServer.sqlServerFamily)
    func twoDatabasesAreNotMixedUp(server: TestServer) async throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let (one, two) = ("berry_diagram_one_\(suffix)", "berry_diagram_two_\(suffix)")
        try await DiagramOnServer.with(
            SQLServerDriver.self, server,
            setUp: [
                "CREATE DATABASE \(one)", "CREATE DATABASE \(two)",
                "CREATE TABLE \(one).dbo.customers (id INT NOT NULL PRIMARY KEY)",
                "USE \(one)", "CREATE TABLE dbo.orders (id INT NOT NULL PRIMARY KEY, customer_id INT REFERENCES dbo.customers (id))",
                "USE \(two)", "CREATE TABLE dbo.stores (id INT NOT NULL PRIMARY KEY)",
                "CREATE TABLE dbo.orders (id INT NOT NULL PRIMARY KEY, store_id INT REFERENCES dbo.stores (id))",
                "USE tempdb",
            ],
            tearDown: ["USE tempdb", "DROP DATABASE \(one)", "DROP DATABASE \(two)"]
        ) { server in
            async let first = server.reading(of: "orders", schema: "dbo", catalog: one)
            async let second = server.reading(of: "orders", schema: "dbo", catalog: two)
            #expect(try await first.lines == ["orders > customers"])
            #expect(try await second.lines == ["orders > stores"])
            let current = try await DiagramOnServer.run("SELECT DB_NAME()", on: server.session.connection)
            #expect(current == [[.text("tempdb")]])
        }
    }

    /// The session stays in another database.
    @Test(arguments: TestServer.sqlServerFamily)
    func aWholeSchemaIsRead(server: TestServer) async throws {
        let name = "berry_diagram_schema_\(UUID().uuidString.prefix(8).lowercased())"
        try await DiagramOnServer.with(
            SQLServerDriver.self, server,
            setUp: [
                "CREATE DATABASE \(name)", "USE \(name)", "CREATE SCHEMA sales",
                "CREATE TABLE dbo.regions (id INT NOT NULL PRIMARY KEY)",
                "CREATE TABLE sales.customers (id INT NOT NULL PRIMARY KEY, region_id INT REFERENCES dbo.regions (id))",
                "CREATE TABLE sales.orders (id INT NOT NULL PRIMARY KEY, customer_id INT REFERENCES sales.customers (id))",
                "CREATE TABLE sales.settings (id INT NOT NULL PRIMARY KEY)",
                "USE tempdb",
            ],
            tearDown: ["USE tempdb", "DROP DATABASE \(name)"]
        ) { server in
            let reading = try await server.reading(.schema("sales", name: "sales", catalog: name))
            #expect(reading.names == ["customers", "orders", "settings"])
            #expect(reading.lines == ["customers > regions", "orders > customers"])
            #expect(reading.model.tables.allSatisfy { $0.state == .loaded })
            // The join names no database, like every statement that is copied.
            try await DiagramOnServer.run("USE \(name)", on: server.session.connection)
            try await server.checkJoin(
                from: TableRef(database: "sales", name: "orders"), to: TableRef(database: "dbo", name: "regions"), catalog: name, keyCount: 2
            )
            #expect(try await server.statements(making: reading.model.tables.map(\.ref), catalog: name).contains("settings"))
        }
    }
}

@MainActor
@Suite("Diagram loading on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct DiagramLoadingMySQLTests {
    /// The connection is in neither of the two databases that the keys join.
    @Test(arguments: TestServer.mysqlFamily)
    func aKeyFromAnotherDatabaseIsShown(server: TestServer) async throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let (shop, sales) = ("berry_diagram_shop_\(suffix)", "berry_diagram_sales_\(suffix)")
        try await DiagramOnServer.with(
            MySQLDriver.self, server,
            setUp: [
                "CREATE DATABASE \(shop)", "CREATE DATABASE \(sales)",
                "CREATE TABLE \(shop).customers (id INT PRIMARY KEY)",
                "CREATE TABLE \(shop).orders (id INT PRIMARY KEY, customer_id INT, FOREIGN KEY (customer_id) REFERENCES \(shop).customers (id))",
                "CREATE TABLE \(sales).invoices (id INT PRIMARY KEY, order_id INT, FOREIGN KEY (order_id) REFERENCES \(shop).orders (id))",
            ],
            tearDown: ["DROP DATABASE \(sales)", "DROP DATABASE \(shop)"]
        ) { server in
            let reading = try await server.reading(of: "orders", schema: shop)
            #expect(reading.model.tables.map(\.ref) == [
                TableRef(database: shop, name: "orders"), TableRef(database: shop, name: "customers"),
                TableRef(database: sales, name: "invoices"),
            ])
            #expect(reading.lines == ["invoices > orders", "orders > customers"])
            try await server.checkJoin(from: TableRef(database: sales, name: "invoices"), to: TableRef(database: shop, name: "customers"), keyCount: 2)
        }
    }

    /// A key from another database does not bring its table along.
    @Test(arguments: TestServer.mysqlFamily)
    func aWholeDatabaseIsRead(server: TestServer) async throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let (shop, sales) = ("berry_diagram_shop_\(suffix)", "berry_diagram_sales_\(suffix)")
        try await DiagramOnServer.with(
            MySQLDriver.self, server,
            setUp: [
                "CREATE DATABASE \(shop)", "CREATE DATABASE \(sales)",
                "CREATE TABLE \(shop).customers (id INT PRIMARY KEY)",
                "CREATE TABLE \(shop).orders (id INT PRIMARY KEY, customer_id INT, FOREIGN KEY (customer_id) REFERENCES \(shop).customers (id))",
                "CREATE TABLE \(shop).settings (id INT PRIMARY KEY)",
                "CREATE TABLE \(sales).invoices (id INT PRIMARY KEY, order_id INT, FOREIGN KEY (order_id) REFERENCES \(shop).orders (id))",
            ],
            tearDown: ["DROP DATABASE \(sales)", "DROP DATABASE \(shop)"]
        ) { server in
            let reading = try await server.reading(.schema(shop, name: shop, catalog: nil))
            #expect(reading.names == ["customers", "orders", "settings"])
            #expect(reading.lines == ["orders > customers"])
            #expect(reading.model.tables.allSatisfy { $0.state == .loaded })
            // The mode of the editor's session is not that of the diagram's.
            try await DiagramOnServer.run("SET SESSION sql_mode = 'ANSI'", on: server.session.connection)
            let sql = try await server.statements(making: reading.model.tables.map(\.ref))
            #expect(sql.contains("CREATE TABLE `settings`") && sql.contains("ENGINE=InnoDB"))
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aLargeSchemaIsReadAsGroups(server: TestServer) async throws {
        let schema = "berry_diagram_\(UUID().uuidString.prefix(8).lowercased())"
        try await DiagramOnServer.with(
            MySQLDriver.self, server, setUp: ["CREATE DATABASE \(schema)"] + LargeSchema.statements(in: schema),
            tearDown: ["DROP DATABASE \(schema)"]
        ) { try await LargeSchema.check(schema, on: $0) }
    }
}

@MainActor
@Suite("Diagram loading on libSQL", .serialized, .enabled(if: LibSQLTestServer.libsql != nil))
struct DiagramLoadingLibSQLTests {
    @Test func aTableIsReadWithItsNeighbours() async throws {
        let server = try #require(LibSQLTestServer.libsql)
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let (customers, orders) = ("berry_customers_\(suffix)", "berry_orders_\(suffix)")
        try await DiagramOnServer.with(
            LibSQLDriver.self,
            .libsql(host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable),
            setUp: [
                "CREATE TABLE \(customers) (id INTEGER PRIMARY KEY, name TEXT)",
                "CREATE TABLE \(orders) (id INTEGER PRIMARY KEY DESC, customer_id INTEGER REFERENCES \(customers))",
            ],
            tearDown: ["DROP TABLE \(orders)", "DROP TABLE \(customers)"]
        ) { server in
            let reading = try await server.reading(of: customers, schema: nil)
            #expect(reading.names == [customers, orders])
            #expect(reading.lines == ["\(orders) > \(customers)"])
            // The first ID is that of the row and never NULL, the second is
            // an ordinary column.
            #expect(reading.model.tables.map { $0.columns.first?.isNullable } == [false, true])
            // The key names no column, so it is the primary key that is meant.
            try await server.checkJoin(from: TableRef(name: customers), to: TableRef(name: orders), keyCount: 1)
        }
    }

    /// Other tests have tables in the same database.
    @Test func theWholeDatabaseIsRead() async throws {
        let server = try #require(LibSQLTestServer.libsql)
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let (customers, orders, settings) = ("berry_customers_\(suffix)", "berry_orders_\(suffix)", "berry_settings_\(suffix)")
        try await DiagramOnServer.with(
            LibSQLDriver.self,
            .libsql(host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable),
            setUp: [
                "CREATE TABLE \(customers) (id INTEGER PRIMARY KEY)",
                "CREATE TABLE \(orders) (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES \(customers))",
                "CREATE TABLE \(settings) (id INTEGER PRIMARY KEY)",
            ],
            tearDown: ["DROP TABLE \(orders)", "DROP TABLE \(customers)", "DROP TABLE \(settings)"]
        ) { server in
            let reading = try await server.reading(.schema(nil, name: "main", catalog: nil))
            let own = reading.model.tables.filter { $0.ref.name.hasSuffix(suffix) }
            #expect(own.map(\.ref.name) == [customers, orders, settings])
            #expect(own.allSatisfy { $0.state == .loaded })
            #expect(reading.lines.filter { $0.contains(suffix) } == ["\(orders) > \(customers)"])
        }
    }
}
