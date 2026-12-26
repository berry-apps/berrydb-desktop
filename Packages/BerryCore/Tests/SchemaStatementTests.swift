import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("What a statement does to tables and views")
struct SchemaStatementTests {
    private typealias Action = SchemaStatement.Action

    /// Each change as `target: action`, with a `?` when it is not certain.
    private func read(_ sql: String, _ driver: DriverID) -> [String] {
        SchemaStatement.changes(in: sql, driver: driver).map { change in
            let target = switch change.target {
            case .object(let name): [name.catalog, name.schema, name.name].compactMap { $0 }.joined(separator: ".")
            case .schema(let name): "schema \(name)"
            case .unnamed(let schema): "in \(schema ?? "any")"
            }
            return "\(target): \(text(change.action))\(change.isCertain ? "" : "?")"
        }
    }

    private func text(_ action: Action) -> String {
        switch action {
        case .created: "created"
        case .dropped: "dropped"
        case .redefined: "redefined"
        case let .column(step, name, traits):
            "column \(name) \(step)" + (traits.map { " " + $0.map { "\($0)" }.sorted().joined(separator: "+") } ?? "")
        case let .index(step, name): "index \(name ?? "-") \(step)"
        case .foreignKeyAdded(let columns): "key \(columns.joined(separator: "+")) added"
        case .primaryKeyAdded(let columns): "primary \(columns.joined(separator: "+")) added"
        case let .constraint(step, name): "constraint \(name ?? "-") \(step)"
        case .droppedWithDependents: "dependents"
        case .other: "other"
        }
    }

    @Test(arguments: [
        ("ALTER TABLE Shop.Orders ADD COLUMN Note text, DROP COLUMN \"Old\"", ["shop.orders: column note added", "shop.orders: column Old dropped"]),
        ("ALTER TABLE IF EXISTS ONLY orders ADD note numeric(10, 2) DEFAULT 0", ["orders: column note added?"]),
        ("ALTER TABLE orders ADD COLUMN IF NOT EXISTS note text", ["orders: column note added?"]),
        ("ALTER TABLE orders ADD COLUMN buyer int REFERENCES people (id)", ["orders: column buyer added", "orders: key buyer added"]),
        ("ALTER TABLE orders ADD CONSTRAINT k FOREIGN KEY (a, \"B\") REFERENCES other (x, y)", ["orders: key a+B added"]),
        ("ALTER TABLE orders ADD CONSTRAINT u UNIQUE (a)", ["orders: index u added", "orders: constraint u added"]),
        ("ALTER TABLE orders ADD PRIMARY KEY (a, b)", ["orders: index - added", "orders: primary a+b added"]),
        ("ALTER TABLE orders ADD CHECK (a > 0), ADD CONSTRAINT x EXCLUDE USING gist (a WITH &&)", [
            "orders: constraint - added", "orders: constraint x added",
        ]),
        ("ALTER TABLE orders ADD COLUMN a int CHECK (a > 0)", ["orders: column a added", "orders: constraint - added"]),
        ("ALTER TABLE orders VALIDATE CONSTRAINT k, ALTER CONSTRAINT f DEFERRABLE", [
            "orders: constraint k altered", "orders: constraint f altered",
        ]),
        ("ALTER TABLE orders DROP CONSTRAINT IF EXISTS k", ["orders: constraint k dropped?"]),
        ("ALTER TABLE orders ALTER COLUMN a TYPE bigint, ALTER b SET NOT NULL, ALTER c DROP DEFAULT", [
            "orders: column a altered type", "orders: column b altered nullable", "orders: column c altered defaultValue",
        ]),
        ("ALTER TABLE orders RENAME a TO b", ["orders: column a dropped", "orders: column b added"]),
        ("ALTER TABLE shop.orders RENAME TO bills", ["shop.orders: dropped", "shop.bills: created"]),
        ("ALTER TABLE shop.orders SET SCHEMA old", ["shop.orders: dropped", "old.orders: created"]),
        ("CREATE UNIQUE INDEX CONCURRENTLY i ON shop.orders USING btree (a)", ["shop.orders: index i added"]),
        ("CREATE INDEX ON orders (a)", ["orders: index - added"]),
        ("DROP INDEX shop.i", ["in shop: index i dropped"]),
        ("ALTER INDEX shop.i RENAME TO j", ["in shop: index i dropped", "in shop: index j added"]),
        ("CREATE OR REPLACE VIEW v AS SELECT 1", ["v: redefined"]),
        ("CREATE MATERIALIZED VIEW v AS SELECT 1", ["v: created"]),
        ("DROP TABLE a, shop.b CASCADE", ["a: dropped", "shop.b: dropped", "in any: dependents?"]),
        ("DROP SCHEMA shop CASCADE", ["schema shop: dropped?", "in any: dependents?"]),
        ("CREATE TEMP TABLE t (id int)", []),
        ("SELECT * INTO copy FROM orders", ["copy: created"]),
        ("CREATE FUNCTION f() RETURNS void LANGUAGE sql AS 'ALTER TABLE t ADD c int'", []),
        ("DO $$ BEGIN ALTER TABLE t ADD c int; END $$", []),
        ("UPDATE t SET a = 'ALTER TABLE t ADD c int' -- DROP TABLE t", []),
        ("BEGIN; ALTER TABLE t ADD c int; COMMIT", ["t: column c added"]),
    ])
    func postgres(sql: String, changes: [String]) {
        #expect(read(sql, .postgres) == changes)
    }

    @Test(arguments: [
        ("ALTER TABLE `shop`.`Orders`\n  ADD COLUMN `Note` text AFTER `id`,\n  DROP INDEX `i`,\n  ADD UNIQUE INDEX `u` (`a`, `b`)", [
            "shop.Orders: column Note added", "shop.Orders: index i dropped", "shop.Orders: index u added",
            "shop.Orders: constraint u added",
        ]),
        ("ALTER TABLE orders ADD (a int, b varchar(3))", ["orders: column a added", "orders: column b added"]),
        ("ALTER TABLE orders CHANGE a b int, CHANGE c c bigint, MODIFY d text", [
            "orders: column a dropped", "orders: column b added", "orders: column c altered", "orders: column d altered",
        ]),
        ("ALTER TABLE orders ADD CONSTRAINT k FOREIGN KEY fk (a) REFERENCES o (id), DROP FOREIGN KEY old", [
            "orders: key a added", "orders: constraint - dropped",
        ]),
        ("ALTER TABLE orders RENAME INDEX i TO j, RENAME COLUMN a TO b", [
            "orders: index i dropped", "orders: index j added", "orders: column a dropped", "orders: column b added",
        ]),
        ("ALTER TABLE orders DROP CHECK k, ALTER CHECK c NOT ENFORCED", ["orders: constraint k dropped", "orders: constraint c altered"]),
        ("ALTER TABLE orders RENAME bills", ["orders: dropped", "bills: created"]),
        ("RENAME TABLE a TO b, c TO shop.d", ["a: dropped", "b: created", "c: dropped", "shop.d: created"]),
        ("CREATE DEFINER=`root`@`%` SQL SECURITY INVOKER VIEW v AS SELECT 1", ["v: created"]),
        ("ALTER ALGORITHM=MERGE VIEW v AS SELECT 2", ["v: redefined"]),
        ("DROP INDEX i ON orders", ["orders: index i dropped"]),
        ("ALTER TABLE t ADD c int /*!80000 INVISIBLE */", ["t: column c added?"]),
        ("CREATE TRIGGER g BEFORE INSERT ON t FOR EACH ROW SET NEW.a = 1", []),
    ])
    func mysql(sql: String, changes: [String]) {
        #expect(read(sql, .mysql) == changes)
    }

    @Test(arguments: [
        ("ALTER TABLE [dbo].[Orders] ADD [a] int, b nvarchar(20) NULL", ["dbo.Orders: column a added", "dbo.Orders: column b added"]),
        ("ALTER TABLE dbo.orders DROP COLUMN a, b", ["dbo.orders: column a dropped", "dbo.orders: column b dropped"]),
        ("ALTER TABLE dbo.orders DROP CONSTRAINT k, COLUMN a", ["dbo.orders: constraint k dropped", "dbo.orders: column a dropped"]),
        ("ALTER TABLE dbo.orders ALTER COLUMN a bigint NOT NULL", ["dbo.orders: column a altered nullable+type"]),
        ("ALTER TABLE dbo.orders WITH NOCHECK ADD CONSTRAINT k FOREIGN KEY (a) REFERENCES dbo.o (id)", ["dbo.orders: key a added"]),
        ("ALTER TABLE dbo.orders WITH CHECK CHECK CONSTRAINT k", ["dbo.orders: constraint k altered"]),
        ("ALTER TABLE dbo.orders NOCHECK CONSTRAINT ALL", ["dbo.orders: constraint - altered"]),
        ("EXEC sp_rename N'[dbo].[orders].[a]', N'b', N'COLUMN'", ["dbo.orders: column a dropped", "dbo.orders: column b added"]),
        ("EXEC sp_rename 'dbo.orders', 'bills'", ["dbo.orders: dropped", "dbo.bills: created"]),
        ("EXEC tidy_up 'dbo.orders', 'bills'", []),
        ("DROP INDEX i ON dbo.orders", ["dbo.orders: index i dropped"]),
        ("CREATE OR ALTER VIEW dbo.v AS SELECT 1 AS a", ["dbo.v: redefined"]),
        ("IF NOT EXISTS (SELECT 1 FROM x) ALTER TABLE dbo.t ADD c int", ["dbo.t: column c added?"]),
        ("CREATE PROCEDURE p AS ALTER TABLE dbo.t ADD c int", []),
    ])
    func sqlServer(sql: String, changes: [String]) {
        #expect(read(sql, .sqlserver) == changes)
    }

    @Test(arguments: [
        ("ALTER TABLE \"orders\" ADD COLUMN \"note\" TEXT", ["orders: column note added"]),
        ("CREATE INDEX main.i ON orders (a)", ["main.orders: index i added"]),
        ("DROP INDEX IF EXISTS i", ["in any: index i dropped?"]),
        ("CREATE TABLE IF NOT EXISTS t (id INTEGER)", ["t: created?"]),
    ])
    func sqlite(sql: String, changes: [String]) {
        #expect(read(sql, .sqlite) == changes)
    }

    @Test func otherEnginesHaveNone() {
        #expect(read("ALTER TABLE t ADD c int", .mongodb).isEmpty)
        #expect(SchemaStatement.leadsWithChange("-- first\n  alter table t add c int"))
        #expect(!SchemaStatement.leadsWithChange("SELECT 1; ALTER TABLE t ADD c int"))
    }
}

/// What the history is told of the transaction a statement ran in.
@Suite("Transaction of a statement in the history")
struct StatementTransactionTests {
    private func makeSession(_ connection: RecordedConnection, _ driver: DriverID) -> Session {
        Session(
            id: UUID(), profileID: UUID(), isProduction: false, config: ConnectionConfig(driver: driver, name: "recorded", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: PostgresDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: true
        )
    }

    @Test func aStatementIsSavedOnceItsTransactionIs() async throws {
        let session = makeSession(RecordedConnection(matching: .contains), .postgres)
        func run(_ sql: String) async throws { for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {} }
        let ends = RecordedHistory.Ends(of: session)
        let recorded = try await RecordedHistory.statements(of: session, ends: ends) {
            ends.clear()
            for sql in [
                "ALTER TABLE t ADD a int", "BEGIN", "ALTER TABLE t ADD b int", "COMMIT", "BEGIN", "ALTER TABLE t ADD c int", "ROLLBACK",
                "BEGIN", "SAVEPOINT s", "ALTER TABLE t ADD d int", "ROLLBACK TO s", "ALTER TABLE t ADD e int", "COMMIT",
            ] { try await run(sql) }
        }
        // ROLLBACK TO leaves the transaction open for what follows it.
        #expect(ends.all == [true, false, false, true])
        #expect(recorded.filter { $0.sql.hasPrefix("ALTER") }.map(\.transaction) == [.saved, .open, .open, .open, .open])
        #expect(recorded.allSatisfy { $0.sessionID == session.id })
    }
}

private let statementTransactionServers: [TestServer] = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// A schema change in a transaction that is rolled back: PostgreSQL and SQL
/// Server undo it, and MySQL and MariaDB have saved it by then
/// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html).
/// Serialized: FreeTDS DB-Library's message handlers are process-global.
@Suite("Transaction of a schema change on servers", .serialized, .enabled(if: !statementTransactionServers.isEmpty))
struct StatementTransactionServerTests {
    @Test(arguments: statementTransactionServers)
    func aRolledBackChangeIsNotSaved(server: TestServer) async throws {
        let isMySQL = TestServer.mysqlFamily.contains { $0.label == server.label }
        let isSQLServer = TestServer.sqlServerFamily.contains { $0.label == server.label }
        let driver: DriverID = isMySQL ? .mysql : isSQLServer ? .sqlserver : .postgres
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        DriverRegistry.register(PostgresDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: isSQLServer ? "master" : server.database
        ), profileID: UUID())
        let table = "bd_origin_\(UUID().uuidString.prefix(8).lowercased())"
        func run(_ sql: String) async throws { for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {} }
        let ends = RecordedHistory.Ends(of: session)
        do {
            let recorded = try await RecordedHistory.statements(of: session, ends: ends) {
                ends.clear()
                try await run(isMySQL ? "START TRANSACTION" : isSQLServer ? "BEGIN TRANSACTION" : "BEGIN")
                try await run("CREATE TABLE \(table) (id int)")
                try await run("ROLLBACK")
                if isMySQL { try await run("DROP TABLE \(table)") }
                try await run("CREATE TABLE \(table) (id int)")
                try await run("DROP TABLE \(table)")
            }
            let created = recorded.filter { $0.sql.hasPrefix("CREATE") }.map(\.transaction)
            #expect(created == [isMySQL ? .saved : .open, .saved])
            #expect(ends.all.contains(false))
            #expect(isMySQL || !ends.all.contains(true))
        } catch {
            _ = try? await run("DROP TABLE \(table)")
            await manager.close(session.id)
            throw error
        }
        await manager.close(session.id)
    }
}
