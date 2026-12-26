import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Changes a table while another session uses it.
private struct BusyTableRun {
    let driver: DriverID
    let server: TestServer
    let schema: String

    func callAsFunction(
        _ body: (_ fixture: AlterationFixture, _ other: AlterationFixture, _ table: TableRef, _ name: String) async throws -> Void
    ) async throws {
        let config = ConnectionConfig(
            driver: driver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let table = TableRef(database: schema, name: AlterationFixture.uniqueName("berry_busy"))
        let name = driver.testDialect.qualifiedName(of: table)
        try await AlterationFixture.run(config, setup: [
            "CREATE TABLE \(name) (id INT NOT NULL PRIMARY KEY, code INT)",
            "INSERT INTO \(name) (id, code) VALUES (1, 5), (2, 5)",
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let manager = ConnectionManager()
            let other = AlterationFixture(session: try await manager.open(config))
            var failure: (any Error)?
            do { try await body(fixture, other, table, name) } catch { failure = error }
            // Before the table is dropped, which would wait for it.
            await manager.close(other.session.id)
            if let failure { throw failure }
        }
    }
}

extension AlterationFixture {
    fileprivate func alterOnline(_ table: TableRef, _ edit: (inout TableDesign) -> Void) async throws {
        let original = try await TableDesign.load(table, from: session.connection.introspector)
        var edited = original
        edit(&edited)
        var alteration = TableAlteration(original: original, edited: edited, driver: session.config.driver)
        alteration.isOnline = true
        try await alteration.apply(on: session)
    }

    fileprivate func design(_ table: TableRef) async throws -> TableDesign {
        try await TableDesign.load(table, from: session.connection.introspector)
    }
}

private func addIndex(_ design: inout TableDesign, isUnique: Bool = false) {
    design.indexes.append(IndexDesign(name: "\(design.name)_code", columns: ["code"], isUnique: isUnique))
}

@Suite("Change of a busy table on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresBusyTableTests {
    private func run(on server: TestServer) -> BusyTableRun {
        DriverRegistry.register(PostgresDriver.self)
        return BusyTableRun(driver: .postgres, server: server, schema: "public")
    }

    /// The build waits for the open transaction, and a write goes through
    /// meanwhile.
    @Test(arguments: TestServer.postgresFamily)
    func writesGoOnWhileAnIndexIsBuilt(server: TestServer) async throws {
        try await run(on: server)() { fixture, other, table, name in
            try await other.rows("BEGIN")
            try await other.rows("UPDATE \(name) SET code = 6 WHERE id = 1")
            let before = try await fixture.rows("SHOW lock_timeout")
            let index = fixture.session.dialect.qualifiedName(of: TableRef(database: table.database, name: "\(table.name)_code"))
            let unfinished = "SELECT 1 FROM pg_index WHERE indexrelid = to_regclass('\(index)') AND NOT indisvalid"
            let building = Task { try await fixture.alterOnline(table) { addIndex(&$0) } }
            try await until { (try? await other.rows(unfinished))?.isEmpty == false }
            try await other.rows("INSERT INTO \(name) (id, code) VALUES (3, 7)")
            // Longer than a statement that others would wait for may wait.
            try await Task.sleep(for: .seconds(OnlineSchemaChange.lockWait + 1))
            #expect(try await !other.rows(unfinished).isEmpty)
            try await other.rows("COMMIT")
            try await building.value
            #expect(try await fixture.design(table).indexes.contains { $0.name == "\(table.name)_code" })
            #expect(try await fixture.rows("SHOW lock_timeout") == before)
        }
    }

    /// Nothing else ends a build that waits for a forgotten transaction, and
    /// what it leaves is named.
    @Test(arguments: TestServer.postgresFamily)
    func aBuildThatWaitsCanBeStopped(server: TestServer) async throws {
        try await run(on: server)() { fixture, other, table, name in
            try await other.rows("BEGIN")
            try await other.rows("UPDATE \(name) SET code = 6 WHERE id = 1")
            let wait = try await fixture.rows("SHOW lock_timeout")
            let index = fixture.session.dialect.qualifiedName(of: TableRef(database: table.database, name: "\(table.name)_code"))
            let unfinished = "SELECT 1 FROM pg_index WHERE indexrelid = to_regclass('\(index)') AND NOT indisvalid"
            let building = Task { try await fixture.alterOnline(table) { addIndex(&$0) } }
            try await until { (try? await other.rows(unfinished))?.isEmpty == false }
            building.cancel()
            let error = try await #require(throws: UnfinishedChangeError.self) { try await building.value }
            #expect(error.remains == .invalidIndex("\(table.name)_code"))
            try await other.rows("ROLLBACK")
            #expect(try await fixture.rows("SHOW lock_timeout") == wait)
            let removal = try #require(error.removal)
            try await fixture.rows(removal)
            #expect(try await !fixture.design(table).indexes.contains { $0.name == "\(table.name)_code" })
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aLockEndsTheWait(server: TestServer) async throws {
        try await run(on: server)() { fixture, other, table, name in
            let before = try await fixture.design(table)
            try await other.rows("BEGIN")
            try await other.rows("UPDATE \(name) SET code = 6 WHERE id = 1")
            await #expect(throws: (any Error).self) {
                try await fixture.alterOnline(table) { $0.columns.append(ColumnDesign(name: "note", type: "text")) }
            }
            #expect(try await fixture.rows("SELECT count(*) FROM \(name)") == [[.int(2)]])
            try await other.rows("ROLLBACK")
            #expect(try await fixture.design(table).hasSameDefinition(as: before))
        }
    }

    /// The rows hold the same code twice, so neither a unique index nor a key
    /// on it can be made, and the old one has to be there afterwards.
    @Test(arguments: TestServer.postgresFamily)
    func whatCannotBeReplacedStays(server: TestServer) async throws {
        try await run(on: server)() { fixture, _, table, name in
            let index = "\(table.name)_id"
            try await fixture.rows("CREATE UNIQUE INDEX \(index) ON \(name) (id)")
            let before = try await fixture.design(table)
            await #expect(throws: (any Error).self) {
                try await fixture.alterOnline(table) { design in
                    for place in design.indexes.indices where design.indexes[place].name == index { design.indexes[place].columns = ["code"] }
                }
            }
            #expect(try await fixture.design(table).hasSameDefinition(as: before))
            await #expect(throws: (any Error).self) {
                try await fixture.alterOnline(table) { design in
                    design.columns[0].isPrimaryKey = false
                    design.columns[1].isPrimaryKey = true
                    design.indexes.append(IndexDesign(name: "\(table.name)_other", columns: ["id", "code"], isUnique: false))
                }
            }
            #expect(try await fixture.design(table).hasSameDefinition(as: before))
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func whatAFailedStepLeavesIsNamed(server: TestServer) async throws {
        try await run(on: server)() { fixture, _, table, _ in
            let index = try await #require(throws: UnfinishedChangeError.self) {
                try await fixture.alterOnline(table) { addIndex(&$0, isUnique: true) }
            }
            #expect(index.remains == .invalidIndex("\(table.name)_code"))
            let removal = try #require(index.removal)
            try await fixture.rows(removal)

        }
    }

    /// The index of the same change is not built either.
    @Test(arguments: TestServer.postgresFamily)
    func rowsThatBreakARuleAreFoundFirst(server: TestServer) async throws {
        try await run(on: server)() { fixture, _, table, name in
            let before = try await fixture.design(table)
            let check = try await #require(throws: RowsInTheWayError.self) {
                try await fixture.alterOnline(table) { design in
                    addIndex(&design)
                    design.checks?.append(CheckDesign(name: "small", condition: "code < 5"))
                }
            }
            #expect(check.requirement.rule == .check(condition: "code < 5"))
            // No row has the number 5, which both codes refer to.
            let key = try await #require(throws: RowsInTheWayError.self) {
                try await fixture.alterOnline(table) { design in
                    design.foreignKeys.append(ForeignKeyDesign(column: "code", referencedTable: table.name, referencedColumn: "id"))
                }
            }
            #expect(key.requirement.rule == .reference(columns: ["code"], table: table.name))
            #expect(try await fixture.design(table).hasSameDefinition(as: before))

            try await fixture.rows("UPDATE \(name) SET code = 1")
            try await fixture.alterOnline(table) { $0.checks?.append(CheckDesign(name: "small", condition: "code < 5")) }
            #expect(try await fixture.design(table).checks?.map(\.name) == ["small"])
        }
    }
}

@Suite("Change of a busy table on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLBusyTableTests {
    @Test(arguments: TestServer.mysqlFamily)
    func theServerRefusesWhatWouldBlock(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let run = BusyTableRun(driver: .mysql, server: server, schema: try #require(server.database))
        try await run() { fixture, _, table, _ in
            let wait = try await fixture.rows("SELECT @@SESSION.lock_wait_timeout")
            try await fixture.alterOnline(table) { addIndex(&$0) }
            let before = try await fixture.design(table)
            #expect(before.indexes.contains { $0.name == "\(table.name)_code" })
            // MariaDB copies a table while others write from 11.2 on.
            if !server.label.contains("MARIADB") {
                await #expect(throws: (any Error).self) {
                    try await fixture.alterOnline(table) { $0.columns[1].type = "varchar(20)" }
                }
                #expect(try await fixture.design(table).hasSameDefinition(as: before))
            }
            #expect(try await fixture.rows("SELECT @@SESSION.lock_wait_timeout") == wait)
        }
    }
}

@Suite("Change of a busy table on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerBusyTableTests {
    /// The Developer edition of the test server builds indexes online.
    @Test(arguments: TestServer.sqlServerFamily)
    func anIndexIsBuiltOnline(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await BusyTableRun(driver: .sqlserver, server: server, schema: "dbo")() { fixture, _, table, _ in
            let wait = try await fixture.rows("SELECT @@LOCK_TIMEOUT")
            try await fixture.alterOnline(table) { addIndex(&$0) }
            #expect(try await fixture.design(table).indexes.contains { $0.name == "\(table.name)_code" })
            #expect(try await fixture.rows("SELECT @@LOCK_TIMEOUT") == wait)
        }
    }
}
