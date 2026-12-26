import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

private let comparisonServers: [TestServer] = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// Runs on each server that is set; skipped when none is.
@Suite("Schema comparison on servers", .serialized, .enabled(if: !comparisonServers.isEmpty))
struct SchemaComparisonServerTests {
    private static let schemas = ["bd_compare_one", "bd_compare_two"]

    private func drop(_ schema: String, _ driver: DriverID) -> [String] {
        switch driver {
        case .postgres: ["DROP SCHEMA IF EXISTS \(schema) CASCADE"]
        case .sqlserver: [
            "DROP VIEW IF EXISTS \(schema).big", "DROP TABLE IF EXISTS \(schema).orders", "DROP TABLE IF EXISTS \(schema).buyer",
            "DROP SCHEMA IF EXISTS \(schema)",
        ]
        default: ["DROP DATABASE IF EXISTS \(schema)"]
        }
    }

    /// Constraints without a name, defaults and references that name the
    /// schema: what a server writes differently in two copies of one script.
    private func create(_ schema: String, _ driver: DriverID) -> [String] {
        let id = switch driver {
        case .postgres: "id serial PRIMARY KEY"
        case .sqlserver: "id int IDENTITY(1,1) PRIMARY KEY"
        default: "id int AUTO_INCREMENT PRIMARY KEY"
        }
        let double = switch driver {
        case .postgres: "twice int GENERATED ALWAYS AS (total * 2) STORED"
        case .sqlserver: "twice AS (total * 2) PERSISTED"
        default: "twice int GENERATED ALWAYS AS (total * 2) STORED"
        }
        return [
            "CREATE \(driver == .mysql ? "DATABASE" : "SCHEMA") \(schema)",
            "CREATE TABLE \(schema).buyer (\(id), code varchar(20) NOT NULL DEFAULT 'none' UNIQUE)",
            """
            CREATE TABLE \(schema).orders (\(id), buyer int, total int DEFAULT 1, placed \(driver == .sqlserver ? "datetime2" : "timestamp")
                NOT NULL DEFAULT CURRENT_TIMESTAMP, \(double), CHECK (total > 0),
                FOREIGN KEY (buyer) REFERENCES \(schema).buyer (id) ON DELETE CASCADE)
            """,
            "CREATE INDEX orders_total ON \(schema).orders (total)",
            view(in: schema, of: schema),
        ]
    }

    private func view(in schema: String, of other: String) -> String {
        "CREATE VIEW \(schema).big AS SELECT o.id, b.code FROM \(other).orders o JOIN \(other).buyer b ON b.id = o.buyer WHERE o.total > 10"
    }

    /// Makes the server stop using the index `orders_total`. Nil where that
    /// takes a build that fails, or a newer server.
    private func disablingIndex(of schema: String, _ driver: DriverID, on session: Session) async throws -> String? {
        guard driver != .postgres else { return nil }
        if driver == .sqlserver { return "ALTER INDEX orders_total ON \(schema).orders DISABLE" }
        var words: [String] = []
        let query = """
            SELECT CAST(COLUMN_NAME AS CHAR) FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = 'information_schema' AND TABLE_NAME = 'STATISTICS' AND COLUMN_NAME IN ('IS_VISIBLE', 'IGNORED')
            """
        for try await event in session.connection.execute(query) {
            if case .rows(let rows) = event, case .text(let text)? = rows.first?.first { words.append(text.uppercased()) }
        }
        guard let word = words.first else { return nil }
        return "ALTER TABLE \(schema).orders ALTER INDEX orders_total \(word == "IGNORED" ? "IGNORED" : "INVISIBLE")"
    }

    /// What a unique index can say of the rows it takes, where the server has
    /// something: NULLS NOT DISTINCT came with PostgreSQL 15.
    private func uniqueness(_ driver: DriverID, on session: Session) async throws -> (clause: String, property: String)? {
        if driver == .sqlserver { return (" WITH (IGNORE_DUP_KEY = ON)", "IGNORE_DUP_KEY = ON") }
        guard driver == .postgres else { return nil }
        var version = 0
        for try await event in session.connection.execute("SELECT current_setting('server_version_num')") {
            if case .rows(let rows) = event, case .text(let text)? = rows.first?.first { version = Int(text) ?? 0 }
        }
        return version >= 150_000 ? (" NULLS NOT DISTINCT", "NULLS NOT DISTINCT") : nil
    }

    @Test(arguments: comparisonServers)
    func twoSchemasFromOneScriptAreEqualUntilOneChanges(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let isPostgres = TestServer.postgresFamily.contains { $0.label == server.label }
        let isSQLServer = TestServer.sqlServerFamily.contains { $0.label == server.label }
        let driver: DriverID = isPostgres ? .postgres : isSQLServer ? .sqlserver : .mysql
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver, name: "compare", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in session.connection.execute(sql) {} }
        }
        func compare(_ ignored: Set<SchemaComparison.Ignorable> = []) async throws -> SchemaComparison {
            var version = ""
            if driver == .mysql {
                for try await event in session.connection.execute("SELECT VERSION()") {
                    if case .rows(let rows) = event, case .text(let text)? = rows.first?.first { version = text }
                }
            }
            let engine = try #require(SchemaSnapshot.Engine(driver: driver, version: version))
            let introspector = try #require(session.connection.introspector as? any TableRulesReading)
            let reader = SchemaSnapshotReader(introspector: introspector, engine: engine, version: version, chunkSize: 2)
            let source = try await reader.read(schemas: [Self.schemas[0]])
            let target = try await reader.read(schemas: [Self.schemas[1]])
            return try SchemaComparison(source: source, target: target, settings: .init(
                sourceSchemas: [Self.schemas[0]], targetSchemas: [Self.schemas[1]], ignored: ignored
            ))
        }
        let cleanUp = Self.schemas.flatMap { drop($0, driver) }
        do {
            try await exec(cleanUp + Self.schemas.flatMap { create($0, driver) })
            let equal = try await compare()
            #expect(equal.entries.count == 3 && equal.isComplete, "\(equal.entries.flatMap(\.gaps))")
            // The account of these tests is the administrator.
            #expect(equal.doubts.isEmpty, "\(equal.doubts)")
            let found = equal.entries.filter { $0.outcome != .equal }
            #expect(found.isEmpty, "\(found.map { "\($0.id.name): \(String(describing: $0.definition)) \($0.rules)" })")

            let other = Self.schemas[1]
            if let disable = try await disablingIndex(of: other, driver, on: session) {
                try await exec([disable])
                let unused = try await compare()
                #expect(unused.entries.filter { $0.outcome == .different }.flatMap(\.rules).flatMap(\.facts).map(\.name) == ["valid"])
            }
            let index = isPostgres ? "DROP INDEX \(other).orders_total" : "DROP INDEX orders_total ON \(other).orders"
            try await exec([
                index, "CREATE UNIQUE INDEX orders_total ON \(other).orders (total)",
                "ALTER TABLE \(other).buyer ADD note varchar(30)",
                // The same words in both, which read the first schema.
                "DROP VIEW \(other).big", view(in: other, of: Self.schemas[0]),
            ])
            let changed = try await compare()
            let names = changed.entries.filter { $0.outcome == .different }.map(\.id.name)
            #expect(names == ["big", "buyer", "orders"], "\(names)")
            #expect(changed.entries.first { $0.id.name == "buyer" }?.definition?.columnsAdded == ["note"])
            #expect(changed.entries.first { $0.id.name == "orders" }?.rules.flatMap(\.facts).map(\.name) == ["unique"])

            if let unique = try await uniqueness(driver, on: session) {
                func remake(_ schema: String, _ clause: String) -> [String] {
                    [
                        isPostgres ? "DROP INDEX \(schema).orders_total" : "DROP INDEX orders_total ON \(schema).orders",
                        "CREATE UNIQUE INDEX orders_total ON \(schema).orders (total)\(clause)",
                    ]
                }
                try await exec(remake(Self.schemas[0], "") + remake(other, unique.clause))
                let remade = try await compare()
                let facts = remade.entries.first { $0.id.name == "orders" }?.rules.flatMap(\.facts) ?? []
                #expect(facts.map(\.name) == ["properties"] && facts.first?.after == unique.property, "\(facts)")
            }
        } catch {
            Issue.record(error)
        }
        try? await exec(cleanUp)
        await manager.close(session.id)
    }
}
