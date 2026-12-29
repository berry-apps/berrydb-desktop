import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Reads the facts of a table on a server while another session holds it in a
/// transaction, and looks for rows that are in the way of a change.
private struct SchemaFactsRun {
    let driver: DriverID
    let server: TestServer
    let schema: String
    /// A write, which every engine holds until the transaction ends.
    let begin: String

    func config() -> ConnectionConfig {
        ConnectionConfig(
            driver: driver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
    }

    func callAsFunction(
        _ body: (_ facts: SchemaFacts.Table, _ server: SchemaServer, _ duplicate: RowCheckResult, _ missing: RowCheckResult) throws -> Void
    ) async throws {
        let table = TableRef(database: schema, name: AlterationFixture.uniqueName("berry_facts"))
        let connection = config()
        let name = driver.testDialect.qualifiedName(of: table)
        try await AlterationFixture.run(connection, setup: [
            "CREATE TABLE \(name) (id INT PRIMARY KEY, code INT, note INT)",
            "INSERT INTO \(name) (id, code, note) VALUES (1, 5, 1), (2, 5, 1)",
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let router = PlanRouter()
            let manager = ConnectionManager()
            let holder = AlterationFixture(session: try await manager.open(connection))
            var failure: (any Error)?
            do {
                try await holder.rows(begin)
                try await holder.rows("UPDATE \(name) SET note = 2 WHERE id = 1")
                let version = await router.serverVersion(of: fixture.session)
                let server = SchemaServer(driver: driver, version: version)
                let facts = await router.schemaFacts(of: [table], on: fixture.session, server: server)
                try await holder.rows("ROLLBACK")

                let unique = SchemaChange.createIndex(table, IndexSpec(name: "u", columns: ["code"], isUnique: true))
                let required = SchemaChange.alterColumn(
                    table, from: ColumnSpec(name: "note", type: "INT"), to: ColumnSpec(name: "note", type: "INT", isNullable: false)
                )
                var results: [RowCheckResult] = []
                for change in [unique, required] {
                    let statement = PlannedStatement(sql: "x", changes: [change])
                    let asked = server.requirements(of: [statement], dialect: fixture.session.dialect)
                    let requirement = try #require(asked.first?.first)
                    results.append(await router.check(requirement, rows: 2, on: fixture.session))
                }
                try body(try #require(facts.tables[table]), server, results[0], results[1])
            } catch {
                failure = error
            }
            _ = try? await holder.rows("ROLLBACK")
            await manager.close(holder.session.id)
            await router.closeAll()
            if let failure { throw failure }
        }
    }
}

@Suite("Schema facts on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLSchemaFactsTests {
    @Test(arguments: TestServer.mysqlFamily)
    func theServerIsAsked(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let schema = try #require(server.database)
        try await SchemaFactsRun(driver: .mysql, server: server, schema: schema, begin: "BEGIN")() { facts, server, duplicate, missing in
            #expect(facts.storage == "InnoDB")
            #expect((facts.bytes ?? 0) > 0)
            // MariaDB comes with the performance schema off.
            if server.engine == .mysql { #expect(facts.use?.sessions == 1) }
            #expect(duplicate == .found)
            #expect(missing == .noneFound)
        }
    }
}

@Suite("Schema facts on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresSchemaFactsTests {
    @Test(arguments: TestServer.postgresFamily)
    func theServerIsAsked(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await SchemaFactsRun(driver: .postgres, server: server, schema: "public", begin: "BEGIN")() { facts, server, duplicate, missing in
            #expect((facts.bytes ?? 0) > 0)
            // Two rows that were never analyzed: the server has no estimate.
            #expect(facts.rows == nil || facts.rows == 2)
            #expect(facts.use?.sessions == 1)
            #expect(facts.use?.oldest != nil)
            #expect(server.isAtLeast(12))
            #expect(duplicate == .found)
            #expect(missing == .noneFound)
        }
    }

    /// Its file still has the pages of the old rows. Without autovacuum, which
    /// could take them away.
    @Test(arguments: TestServer.postgresFamily)
    func anAnalyzedTableThatWasEmptiedHasNoRows(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let table = TableRef(database: "public", name: AlterationFixture.uniqueName("berry_emptied"))
        let name = DriverID.postgres.testDialect.qualifiedName(of: table)
        let run = SchemaFactsRun(driver: .postgres, server: server, schema: "public", begin: "BEGIN")
        try await AlterationFixture.run(run.config(), setup: [
            "CREATE TABLE \(name) (id INT) WITH (autovacuum_enabled = false)",
            "INSERT INTO \(name) VALUES (1), (2)",
            "DELETE FROM \(name)",
            "ANALYZE \(name)",
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let router = PlanRouter()
            let version = await router.serverVersion(of: fixture.session)
            let facts = await router.schemaFacts(
                of: [table], on: fixture.session, server: SchemaServer(driver: .postgres, version: version)
            )
            await router.closeAll()
            let read = try #require(facts.tables[table])
            #expect(read.rows == 0 && (read.bytes ?? 0) > 0)
        }
    }

    /// The rows are in a partition of a partition.
    @Test(arguments: TestServer.postgresFamily)
    func aPartitionedTableHasTheSizeOfItsPartitions(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let table = TableRef(database: "public", name: AlterationFixture.uniqueName("berry_parts"))
        func name(_ suffix: String) -> String {
            DriverID.postgres.testDialect.qualifiedName(of: TableRef(database: "public", name: table.name + suffix))
        }
        let run = SchemaFactsRun(driver: .postgres, server: server, schema: "public", begin: "BEGIN")
        try await AlterationFixture.run(run.config(), setup: [
            "CREATE TABLE \(name("")) (id INT, part INT) PARTITION BY RANGE (id)",
            "CREATE TABLE \(name("_a")) PARTITION OF \(name("")) FOR VALUES FROM (0) TO (100) PARTITION BY LIST (part)",
            "CREATE TABLE \(name("_a1")) PARTITION OF \(name("_a")) FOR VALUES IN (1)",
            "INSERT INTO \(name("")) VALUES (1, 1), (2, 1)",
        ], cleanup: ["DROP TABLE IF EXISTS \(name(""))"]) { fixture in
            let router = PlanRouter()
            let version = await router.serverVersion(of: fixture.session)
            let partition = TableRef(database: "public", name: table.name + "_a1")
            let facts = await router.schemaFacts(
                of: [table, partition], on: fixture.session, server: SchemaServer(driver: .postgres, version: version)
            )
            await router.closeAll()
            let whole = try #require(facts.tables[table]), part = try #require(facts.tables[partition])
            #expect((part.bytes ?? 0) > 0 && whole.bytes == part.bytes && whole.rows == nil)
        }
    }
}

@Suite("Schema facts on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerSchemaFactsTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func theServerIsAsked(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await SchemaFactsRun(driver: .sqlserver, server: server, schema: "dbo", begin: "BEGIN TRANSACTION")() { facts, _, duplicate, missing in
            #expect(facts.rows == 2)
            #expect((facts.bytes ?? 0) > 0)
            #expect(facts.use?.sessions == 1)
            #expect(duplicate == .notChecked(.noReadOnlyConnection))
            #expect(missing == .notChecked(.noReadOnlyConnection))
        }
    }
}
