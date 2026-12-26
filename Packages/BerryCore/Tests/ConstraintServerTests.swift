import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// A table with two rows whose `code` is 5 twice and whose `sku` is not
/// repeated, a unique constraint on `sku` and a check on `total`.
private struct ConstraintRun {
    let driver: DriverID
    let server: TestServer
    let schema: String

    func callAsFunction(
        key: String = "PRIMARY KEY", _ body: (AlterationFixture, _ table: TableRef, _ name: String) async throws -> Void
    ) async throws {
        let connection = ConnectionConfig(
            driver: driver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let table = TableRef(database: schema, name: AlterationFixture.uniqueName("berry_keys"))
        let name = driver.testDialect.qualifiedName(of: table)
        func named(_ part: String) -> String { "\(table.name)_\(part)" }
        try await AlterationFixture.run(connection, setup: [
            """
            CREATE TABLE \(name) (
                id INT NOT NULL, sku INT NOT NULL, code INT, total INT, CONSTRAINT \(named("pk")) \(key) (id),
                CONSTRAINT \(named("sku")) UNIQUE (sku), CONSTRAINT \(named("total")) CHECK (total > 0)
            )
            """,
            "INSERT INTO \(name) (id, sku, code, total) VALUES (1, 10, 5, 1), (2, 20, 5, 2)",
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            try await body(fixture, table, name)
        }
    }

    func expectConstraintsChange() async throws {
        try await self() { fixture, table, name in
            func load() async throws -> TableDesign { try await TableDesign.load(table, from: fixture.session.connection.introspector) }
            let before = try await load()
            #expect(before.keys?.primaryKey?.columns == ["id"])
            #expect(before.keys?.references == [])
            let check = try #require(before.checks?.first)
            #expect(before.checks?.count == 1 && check.isRead && check.extras.isEmpty)
            #expect(check.condition.contains("total") && check.name == "\(table.name)_total")

            // A key on values that repeat leaves the table as it was.
            await #expect(throws: (any Error).self) {
                try await fixture.alter(table) { design in
                    design.columns[0].isPrimaryKey = false
                    design.columns[2].isPrimaryKey = true
                }
            }
            #expect(try await load().hasSameDefinition(as: before))

            try await fixture.alter(table) { design in
                design.columns[0].isPrimaryKey = false
                design.columns[1].isPrimaryKey = true
            }
            let moved = try await load()
            #expect(moved.keys?.primaryKey?.columns == ["sku"])
            #expect(moved.keys?.primaryKey?.name == before.keys?.primaryKey?.name)
            #expect(moved.checks?.map(\.condition) == before.checks?.map(\.condition))

            try await fixture.alter(table) { $0.indexes.removeAll { $0.name == "\(table.name)_sku" } }
            #expect(try await !load().indexes.contains { $0.name == "\(table.name)_sku" })

            // A check that a row breaks leaves the old one in force.
            await #expect(throws: (any Error).self) { try await fixture.alter(table) { $0.checks?[0].condition = "total > 1" } }
            #expect(try await load().checks?.map(\.condition) == before.checks?.map(\.condition))

            try await fixture.alter(table) { design in
                design.checks?[0].condition = "total >= 1"
                design.checks?.append(CheckDesign(name: "\(table.name)_code", condition: "code < 9"))
            }
            await #expect(throws: DriverError.self) { try await fixture.rows("INSERT INTO \(name) (id, sku, code, total) VALUES (3, 30, 9, 1)") }
            await #expect(throws: DriverError.self) { try await fixture.rows("INSERT INTO \(name) (id, sku, code, total) VALUES (3, 30, 1, 0)") }
            try await fixture.alter(table) { $0.checks = [] }
            try await fixture.rows("INSERT INTO \(name) (id, sku, code, total) VALUES (3, 30, 9, 0)")
            #expect(try await load().checks == [])
        }
    }
}

@Suite("Keys and checks on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresConstraintServerTests {
    @Test(arguments: TestServer.postgresFamily)
    func keysAndChecksChange(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await ConstraintRun(driver: .postgres, server: server, schema: "public").expectConstraintsChange()
    }

    /// Both are more than their columns, which the server's text tells.
    @Test(arguments: TestServer.postgresFamily)
    func whatFollowsTheConstraintIsRead(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await ConstraintRun(driver: .postgres, server: server, schema: "public")() { fixture, table, name in
            try await fixture.rows("ALTER TABLE \(name) ADD CONSTRAINT \(table.name)_late UNIQUE (id, sku) DEFERRABLE")
            try await fixture.rows("ALTER TABLE \(name) ADD CONSTRAINT \(table.name)_big CHECK (code > 100) NOT VALID")
            let read = try await TableDesign.load(table, from: fixture.session.connection.introspector)
            #expect(read.indexes.first { $0.name == "\(table.name)_late" }?.extras == ["DEFERRABLE"])
            #expect(read.checks?.first { $0.name == "\(table.name)_big" }?.extras == ["NOT VALID"])
        }
    }
}

@Suite("Keys and checks on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLConstraintServerTests {
    @Test(arguments: TestServer.mysqlFamily)
    func keysAndChecksChange(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        try await ConstraintRun(driver: .mysql, server: server, schema: try #require(server.database)).expectConstraintsChange()
    }
}

@Suite("Keys and checks on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerConstraintServerTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func keysAndChecksChange(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await ConstraintRun(driver: .sqlserver, server: server, schema: "dbo").expectConstraintsChange()
    }

    /// Left to the server, a new primary key would be clustered.
    @Test(arguments: TestServer.sqlServerFamily)
    func aNonclusteredKeyStaysOne(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let run = ConstraintRun(driver: .sqlserver, server: server, schema: "dbo")
        try await run(key: "PRIMARY KEY NONCLUSTERED") { fixture, table, _ in
            try await fixture.alter(table) { $0.columns[1].isPrimaryKey = true }
            let read = try await TableDesign.load(table, from: fixture.session.connection.introspector)
            #expect(read.keys?.primaryKey?.columns == ["id", "sku"])
            #expect(read.keys?.primaryKey?.isClustered == false)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aCheckThatIsOffStaysOff(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await ConstraintRun(driver: .sqlserver, server: server, schema: "dbo")() { fixture, table, name in
            try await fixture.rows("ALTER TABLE \(name) NOCHECK CONSTRAINT \(table.name)_total")
            await #expect(throws: BlockedEditsError.self) { try await fixture.alter(table) { $0.checks?[0].condition = "total > 5" } }
            try await fixture.alter(table) { $0.checks?[0].name = "renamed_\(table.name)" }
            let read = try await TableDesign.load(table, from: fixture.session.connection.introspector)
            #expect(read.checks?.map(\.name) == ["renamed_\(table.name)"])
            #expect(read.checks?.map(\.extras) == [["NOCHECK CONSTRAINT"]])
        }
    }
}
