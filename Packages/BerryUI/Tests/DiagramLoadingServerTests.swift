import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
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
        DriverRegistry.register(driver)
        let config = ConnectionConfig(
            driver: driver.id, name: "diagram", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        )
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

    func reading(of name: String, schema: String, catalog: String? = nil) async throws -> DiagramReading {
        let table = SchemaObject(kind: .table, name: name, database: schema, catalog: catalog)
        let loader = DiagramLoader(table: table, session: session, reader: reader)
        let (ended, end) = AsyncStream.makeStream(of: DiagramReading.self)
        loader.onEnd = { end.yield($0) }
        loader.start()
        let reading = try #require(try await within { await ended.first { _ in true } })
        #expect(reading.interruption == nil)
        #expect(reading.model.tables.allSatisfy { $0.state == .loaded })
        return reading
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

            let named = "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'BerryDB diagram' AND datname = current_database()"
            let count = try await DiagramOnServer.run(named, on: server.session.connection)
            #expect(count.first?.first != .int(0))
        }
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
}
