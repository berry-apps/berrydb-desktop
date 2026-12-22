import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// A session on a test server that drops objects the way the sidebar does:
/// the object comes from the introspector, its statement from the session's
/// dialect, and it runs approved through `QueryService`.
private struct DropFixture: Sendable {
    struct Approve: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }
    }

    let session: Session

    @discardableResult
    func rows(_ sql: String) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    func objects(in schema: String?) async throws -> [SchemaObject] {
        try await session.connection.introspector.objects(in: schema)
    }

    /// The object as the sidebar lists it, or fails the test.
    func object(_ kind: SchemaObjectKind, _ name: String, in schema: String?) async throws -> SchemaObject {
        try #require(try await objects(in: schema).first { $0.kind == kind && $0.name == name })
    }

    func statement(for object: SchemaObject) -> String? {
        session.dialect.dropObjectSQL(kind: object.kind, ref: TableRef(database: object.database, name: object.name))
    }

    func drop(_ object: SchemaObject) async throws {
        let sql = try #require(statement(for: object))
        let authorization = try #require(await QueryService.authorize([sql], on: session, presenter: Approve()))
        defer { authorization.finish() }
        for try await _ in QueryService.execute(sql, on: session, recordHistory: false, authorization: authorization) {}
    }

    static func uniqueName(_ prefix: String) -> String {
        "\(prefix)_\(UUID().uuidString.prefix(8).lowercased())"
    }

    /// Runs `setup` and `body`, and `cleanup` whatever they throw.
    static func run(
        _ config: ConnectionConfig, setup: [String], cleanup: [String], _ body: (DropFixture) async throws -> Void
    ) async throws {
        let manager = ConnectionManager()
        let fixture = DropFixture(session: try await manager.open(config))
        var failure: (any Error)?
        do {
            for sql in setup { for try await _ in fixture.session.connection.execute(sql) {} }
            try await body(fixture)
        } catch {
            failure = error
        }
        for sql in cleanup {
            do { for try await _ in fixture.session.connection.execute(sql) {} } catch {}
        }
        await manager.close(fixture.session.id)
        if let failure { throw failure }
    }
}

private func config(_ driver: DriverID, _ server: TestServer) -> ConnectionConfig {
    ConnectionConfig(
        driver: driver, name: server.label, host: server.host, port: server.port,
        username: server.username, password: server.password, database: server.database
    )
}

@Suite("Drop object on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresDropObjectTests {
    /// `sales."Orders_x"` beside `public.orders_x`: written without quotes
    /// and schema, the statement drops the second one. The search path also
    /// holds a table spelled exactly like the selected one, ahead of it.
    @Test(arguments: TestServer.postgresFamily)
    func dropLeavesTheSameNamedTablesOfOtherSchemas(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let sales = DropFixture.uniqueName("berry_sales")
        let first = DropFixture.uniqueName("berry_first")
        let mixed = DropFixture.uniqueName("Orders")
        let lower = mixed.lowercased()
        try await DropFixture.run(
            config(.postgres, server),
            setup: [
                "CREATE SCHEMA \(sales)", "CREATE SCHEMA \(first)", "SET search_path TO \(first), public",
                "CREATE TABLE public.\(lower) (id int)", "INSERT INTO public.\(lower) VALUES (1)",
                "CREATE TABLE \(first).\"\(mixed)\" (id int)",
                "CREATE TABLE \(sales).\"\(mixed)\" (id int)",
                "CREATE INDEX \"\(mixed)_idx\" ON \(sales).\"\(mixed)\" (id)",
                "CREATE VIEW \(sales).\"\(mixed) view\" AS SELECT id FROM public.\(lower)",
            ],
            cleanup: [
                "DROP SCHEMA IF EXISTS \(sales) CASCADE", "DROP SCHEMA IF EXISTS \(first) CASCADE",
                "DROP TABLE IF EXISTS public.\(lower)",
            ]
        ) { fixture in
            let table = try await fixture.object(.table, mixed, in: sales)

            // The sidebar lists no indexes on PostgreSQL.
            try await fixture.drop(SchemaObject(kind: .index, name: "\(mixed)_idx", database: sales))
            try await fixture.drop(try await fixture.object(.view, "\(mixed) view", in: sales))
            try await fixture.drop(table)

            #expect(try await fixture.objects(in: sales).isEmpty)
            #expect(try await fixture.objects(in: first).map(\.name) == [mixed])
            #expect(try await fixture.rows("SELECT id FROM public.\(lower)") == [[.int(1)]])

            await #expect(throws: DriverError.self) { try await fixture.drop(table) }
        }
    }

    /// The routine and trigger names the sidebar holds do not identify one
    /// object, so no statement is written for them.
    @Test(arguments: TestServer.postgresFamily)
    func listedRoutinesAndTriggersHaveNoStatement(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = DropFixture.uniqueName("berry_drop")
        try await DropFixture.run(
            config(.postgres, server),
            setup: [
                "CREATE SCHEMA \(schema)",
                "CREATE FUNCTION \(schema).twice(a int) RETURNS int LANGUAGE sql AS 'SELECT a * 2'",
                "CREATE FUNCTION \(schema).twice(a text) RETURNS text LANGUAGE sql AS 'SELECT a || a'",
                "CREATE PROCEDURE \(schema).noop() LANGUAGE sql AS 'SELECT 1'",
                "CREATE FUNCTION \(schema).keep() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'",
                "CREATE TABLE \(schema).a (id int)", "CREATE TABLE \(schema).b (id int)",
                "CREATE TRIGGER audit BEFORE INSERT ON \(schema).a FOR EACH ROW EXECUTE FUNCTION \(schema).keep()",
                "CREATE TRIGGER audit BEFORE INSERT ON \(schema).b FOR EACH ROW EXECUTE FUNCTION \(schema).keep()",
            ],
            cleanup: ["DROP SCHEMA IF EXISTS \(schema) CASCADE"]
        ) { fixture in
            let listed = try await fixture.objects(in: schema).filter { ![.table, .view].contains($0.kind) }
            #expect(listed.count == 5)
            #expect(listed.allSatisfy { fixture.statement(for: $0) == nil })
        }
    }
}

@Suite("Drop object on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLDropObjectTests {
    /// Every kind the sidebar lists, in a database that is not the current
    /// one and holds the same names as another.
    @Test(arguments: TestServer.mysqlFamily)
    func dropLeavesTheSameNamedObjectsOfOtherDatabases(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let sales = DropFixture.uniqueName("berry_sales")
        let other = DropFixture.uniqueName("berry_other")
        let setup = [sales, other].flatMap { database in
            [
                "CREATE DATABASE \(database)",
                "CREATE TABLE \(database).`my ``orders` (id INT)",
                "CREATE VIEW \(database).`open orders` AS SELECT 1 AS id",
                "CREATE TRIGGER \(database).`audit;x` BEFORE INSERT ON \(database).`my ``orders` FOR EACH ROW SET NEW.id = 1",
                "CREATE PROCEDURE \(database).`do;x`() SELECT 1",
                "CREATE FUNCTION \(database).`twice;x`(a INT) RETURNS INT DETERMINISTIC NO SQL RETURN a * 2",
            ]
        }
        try await DropFixture.run(
            config(.mysql, server), setup: setup + ["USE \(other)"],
            cleanup: [sales, other].map { "DROP DATABASE IF EXISTS \($0)" }
        ) { fixture in
            let kept = try await fixture.objects(in: other)
            #expect(Set(kept.map(\.kind)) == [.table, .view, .trigger, .procedure, .function])
            let trigger = try await fixture.object(.trigger, "audit;x", in: sales)

            try await fixture.drop(trigger)
            await #expect(throws: DriverError.self) { try await fixture.drop(trigger) }
            for object in try await fixture.objects(in: sales) { try await fixture.drop(object) }

            #expect(try await fixture.objects(in: sales).isEmpty)
            #expect(Set(try await fixture.objects(in: other)) == Set(kept))
        }
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Drop object on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerDropObjectTests {
    /// Every kind the sidebar lists, under names that go on with a statement
    /// of their own: one holds a semicolon, one also closes its bracket.
    @Test(arguments: TestServer.sqlServerFamily, [";", "]; "])
    func aNameHoldingAStatementDropsOnlyItsObject(server: TestServer, separator: String) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let dialect = SQLServerDialect()
        let schema = DropFixture.uniqueName("berry_sales")
        let victim = DropFixture.uniqueName("berry_victim")
        let name = "a\(separator)DROP TABLE dbo.\(victim); --"
        func quoted(_ suffix: String, _ schema: String) -> String {
            dialect.qualifiedName(of: TableRef(database: schema, name: name + suffix))
        }
        let objects: [(suffix: String, create: String)] = [
            ("t", "TRIGGER"), ("v", "VIEW"), ("p", "PROCEDURE"), ("f", "FUNCTION"), ("", "TABLE"),
        ]
        try await DropFixture.run(
            config(.sqlserver, server),
            setup: [
                "CREATE SCHEMA \(schema)",
                "CREATE TABLE dbo.\(victim) (id INT)",
                "CREATE TABLE \(quoted("", "dbo")) (id INT)",
                "CREATE TABLE \(quoted("", schema)) (id INT)",
                "CREATE TRIGGER \(quoted("t", schema)) ON \(quoted("", schema)) AFTER INSERT AS SET NOCOUNT ON",
                "CREATE VIEW \(quoted("v", schema)) AS SELECT 1 AS id",
                "CREATE PROCEDURE \(quoted("p", schema)) AS SELECT 1",
                "CREATE FUNCTION \(quoted("f", schema))(@a INT) RETURNS INT AS BEGIN RETURN @a END",
            ],
            cleanup: objects.map { "DROP \($0.create) IF EXISTS \(quoted($0.suffix, schema))" }
                + [
                    "DROP SCHEMA IF EXISTS \(schema)", "DROP TABLE IF EXISTS dbo.\(victim)",
                    "DROP TABLE IF EXISTS \(quoted("", "dbo"))",
                ]
        ) { fixture in
            let table = try await fixture.object(.table, name, in: schema)
            let listed = try await fixture.objects(in: schema)
            #expect(Set(listed.map(\.kind)) == [.table, .view, .trigger, .procedure, .function])

            for object in listed where object.kind != .table { try await fixture.drop(object) }
            try await fixture.drop(table)

            #expect(try await fixture.objects(in: schema).isEmpty)
            let others = try await fixture.objects(in: "dbo").map(\.name)
            #expect(others.contains(victim))
            #expect(others.contains(name))

            await #expect(throws: DriverError.self) { try await fixture.drop(table) }
        }
    }
}

@Suite("Drop object on libSQL", .serialized, .enabled(if: LibSQLTestServer.libsql != nil))
struct LibSQLDropObjectTests {
    @Test func everyListedKindIsDroppedByItsName() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        let kept = DropFixture.uniqueName("berry_kept")
        let table = DropFixture.uniqueName("Berry; \"drop\"")
        let quoted = SQLiteDialect().quoteIdentifier(table)
        let suffix = String(table.suffix(8))
        try await DropFixture.run(
            .libsql(
                host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
            ),
            setup: [
                "CREATE TABLE \(kept) (id INTEGER)",
                "CREATE TABLE \(quoted) (id INTEGER)",
                "CREATE INDEX \"idx \(suffix)\" ON \(quoted) (id)",
                "CREATE TRIGGER \"trg \(suffix)\" AFTER INSERT ON \(quoted) BEGIN SELECT 1; END",
                "CREATE VIEW \"view \(suffix)\" AS SELECT 1 AS id",
            ],
            cleanup: [
                "DROP VIEW IF EXISTS \"view \(suffix)\"", "DROP TABLE IF EXISTS \(quoted)", "DROP TABLE IF EXISTS \(kept)",
            ]
        ) { fixture in
            let selected = [
                try await fixture.object(.trigger, "trg \(suffix)", in: nil),
                try await fixture.object(.index, "idx \(suffix)", in: nil),
                try await fixture.object(.view, "view \(suffix)", in: nil),
                try await fixture.object(.table, table, in: nil),
            ]
            for object in selected { try await fixture.drop(object) }

            let names = Set(try await fixture.objects(in: nil).map(\.name))
            #expect(names.isDisjoint(with: selected.map(\.name)))
            #expect(names.contains(kept))

            for object in selected {
                await #expect(throws: DriverError.self) { try await fixture.drop(object) }
            }
        }
    }
}
