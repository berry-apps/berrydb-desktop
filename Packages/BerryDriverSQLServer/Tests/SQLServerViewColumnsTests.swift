import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

@Suite("Columns of a view as SQL Server describes them")
struct SQLServerViewColumnTests {
    private static let view = TableRef(database: "sales", name: "v3")

    /// A row of `viewColumnsSQL(of:)`.
    private static func row(
        _ name: String?, _ schema: String? = nil, _ table: String? = nil, _ column: String? = nil, server: String? = nil,
        database: String? = "app", error: Int64? = nil
    ) -> [BerryValue] {
        func value(_ text: String?) -> BerryValue { text.map { .text($0) } ?? .null }
        return [
            value(name), value(server), value(table == nil ? nil : database), value(schema), value(table), value(column),
            error.map { .int($0) } ?? .null, .text("app"),
        ]
    }

    private static func step(_ table: String, _ column: String, in catalog: String? = nil) -> ViewColumns.Origin {
        .column(ViewColumnStep(table: TableRef(database: "dbo", name: table, catalog: catalog), column: column))
    }

    @Test func aRenamedColumnKeepsItsOrigin() throws {
        let columns = try SQLServerIntrospector.viewColumns(from: [
            Self.row("amount", "dbo", "orders", "total"), Self.row("title", "dbo", "jobs", "name", database: "msdb"),
            Self.row("id", "dbo", "orders", "id", database: nil),
        ], of: Self.view)
        #expect(columns.origin(of: "amount") == Self.step("orders", "total") && columns.origin(of: "id") == Self.step("orders", "id"))
        #expect(columns.origin(of: "title") == Self.step("jobs", "name", in: "msdb"))
    }

    /// For a UNION the server names the view itself.
    @Test func anExpressionAndAUnionHaveNoSingleColumn() throws {
        let columns = try SQLServerIntrospector.viewColumns(from: [Self.row("twice"), Self.row("id", "sales", "v3", "id")], of: Self.view)
        #expect(columns == ViewColumns(placed: [("twice", .noSingleColumn), ("id", .noSingleColumn)]))
        // Another view of that name is a source.
        let other = try SQLServerIntrospector.viewColumns(from: [Self.row("id", "dbo", "v3", "id")], of: Self.view)
        #expect(other.origin(of: "id") == Self.step("v3", "id"))
    }

    @Test func aSourceThatIsNotWholeIsNotKnown() throws {
        let columns = try SQLServerIntrospector.viewColumns(from: [
            Self.row("a", nil, "orders", "id"), Self.row("b", "dbo", "orders", nil), Self.row("c", "dbo", "orders", "id", server: "far"),
        ], of: Self.view)
        #expect(["a", "b", "c"].map { columns.origin(of: $0) } == Array(repeating: .notKnown(.columnsNotResolved), count: 3))
    }

    @Test func anErrorIsAReasonAndNoColumn() throws {
        let reasons: [(Int64, RoutineGap)] = [(229, .missingRight(nil)), (230, .missingRight(nil)), (1222, .locked), (601, .locked), (208, .failed(code: "208"))]
        for (number, gap) in reasons {
            #expect(try SQLServerIntrospector.viewColumns(from: [Self.row(nil, error: number)], of: Self.view) == ViewColumns(gap: gap))
        }
        #expect(try SQLServerIntrospector.viewColumns(from: [], of: Self.view) == ViewColumns(gap: .notGiven))
    }

    /// The query of the view is an argument, and nothing else is sent.
    @Test func noStatementIsExecuted() async throws {
        let view = TableRef(database: "sales", name: "it's]")
        #expect(SQLServerIntrospector.viewColumnsSQL(of: view) == """
            SELECT name, source_server, source_database, source_schema, source_table, source_column, error_number, DB_NAME()
            FROM sys.dm_exec_describe_first_result_set(N'SELECT * FROM [sales].[it''s]]]', NULL, 1)
            WHERE ISNULL(is_hidden, 0) = 0
            ORDER BY column_ordinal
            """)
        try await withStubIntrospector { introspector in
            let heard = try await statementsHeard {
                let columns = try await introspector.columns(ofView: view)
                #expect(columns == ViewColumns(gap: .notGiven))
            }
            #expect(heard == [SQLServerIntrospector.limited(SQLServerIntrospector.viewColumnsSQL(of: view), to: 3_000)])
        }
    }

    @Test func aLockIsSaid() async throws {
        try await withStubIntrospector(script: { $0.contains("dm_exec_describe_first_result_set") ? .lockTimeout : nil }) { introspector in
            let columns = try await introspector.columns(ofView: TableRef(database: "dbo", name: "v1"))
            #expect(columns == ViewColumns(gap: .locked))
        }
    }
}

/// Runs on every SQL Server that is set, in a database of its own.
@Suite("Columns of a view on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerViewColumnsServerTests {
    private static let database = "bd_view_columns"

    private func run(_ statements: [String], on connection: SQLServerConnection) async throws {
        for sql in statements { for try await _ in connection.execute(sql) {} }
    }

    private func withViews(_ server: TestServer, _ body: (SQLServerConnection, SQLServerIntrospector) async throws -> Void) async throws {
        let connection = try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: "master"
        ))
        let drops = [
            "USE master",
            """
            IF DB_ID('\(Self.database)') IS NOT NULL BEGIN
                ALTER DATABASE \(Self.database) SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
                DROP DATABASE \(Self.database);
            END
            """,
        ]
        do {
            try await run(drops + [
                "CREATE DATABASE \(Self.database)", "USE \(Self.database)", "CREATE SCHEMA sales",
                "CREATE TABLE orders (id int PRIMARY KEY, total int)", "CREATE TABLE sales.customers (id int PRIMARY KEY, name nvarchar(20))",
                "INSERT INTO orders VALUES (1, 2)", "CREATE SYNONYM syn FOR sales.customers",
                "CREATE VIEW v1 AS SELECT total AS amount, total * 2 AS twice FROM orders", "CREATE VIEW v2 AS SELECT amount AS paid FROM v1",
                "CREATE VIEW united AS SELECT id FROM orders UNION SELECT id FROM sales.customers",
                "CREATE VIEW derived AS SELECT s.id, c.name AS title FROM (SELECT total AS id FROM orders) s JOIN syn c ON c.id = s.id",
                "CREATE VIEW broken AS SELECT id, 1 / (id - id) AS never FROM orders",
                "CREATE USER viewer WITHOUT LOGIN", "GRANT SELECT ON v1 TO viewer",
            ], on: connection)
            try await body(connection, SQLServerIntrospector(connection: connection))
        } catch {
            try? await run(["REVERT"] + drops, on: connection)
            await connection.close()
            throw error
        }
        try await run(drops, on: connection)
        await connection.close()
    }

    private func column(_ table: String, _ name: String, schema: String = "dbo") -> ViewColumns.Origin {
        .column(ViewColumnStep(table: TableRef(database: schema, name: table), column: name))
    }

    private func view(_ name: String) -> TableRef { TableRef(database: "dbo", name: name) }

    /// The key of the table is not in `v1`, and the server adds it to its
    /// answer as hidden.
    @Test(arguments: TestServer.sqlServerFamily)
    func hiddenKeyColumnsAreLeftOut(server: TestServer) async throws {
        try await withViews(server) { _, introspector in
            let v1 = try await introspector.columns(ofView: view("v1"))
            #expect(v1 == ViewColumns(placed: [("amount", column("orders", "total")), ("twice", .noSingleColumn)]))
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func theServerLooksThroughViewsAndSynonyms(server: TestServer) async throws {
        try await withViews(server) { _, introspector in
            let v2 = try await introspector.columns(ofView: view("v2")), united = try await introspector.columns(ofView: view("united"))
            #expect(v2.origin(of: "paid") == column("orders", "total") && united.origin(of: "id") == .noSingleColumn)
            let derived = try await introspector.columns(ofView: view("derived"))
            #expect(derived.origin(of: "id") == column("orders", "total"))
            #expect(derived.origin(of: "title") == column("customers", "name", schema: "sales"))
        }
    }

    /// One branch must not stand for all of them.
    @Test(arguments: TestServer.sqlServerFamily)
    func aUnionInsideHasNoSingleColumn(server: TestServer) async throws {
        try await withViews(server) { connection, introspector in
            for word in ["UNION", "UNION ALL"] {
                let union = "SELECT id FROM orders \(word) SELECT id FROM sales.customers"
                try await run([
                    "CREATE OR ALTER VIEW inner_union AS SELECT s.id FROM (\(union)) s",
                    "CREATE OR ALTER VIEW with_union AS WITH w AS (\(union)) SELECT w.id FROM w",
                    "CREATE OR ALTER VIEW outer_union AS \(union)", "CREATE OR ALTER VIEW behind AS SELECT id FROM outer_union",
                ], on: connection)
                for name in ["inner_union", "with_union", "outer_union"] {
                    let origin = try await introspector.columns(ofView: view(name)).origin(of: "id")
                    #expect(origin == .noSingleColumn, "\(word) \(name)")
                }
                #expect(try await introspector.columns(ofView: view("behind")).origin(of: "id") == column("outer_union", "id"), "\(word)")
            }
        }
    }

    /// The server adds the key of the joined table as hidden.
    @Test(arguments: TestServer.sqlServerFamily)
    func aJoinHasOnlyTheColumnsOfTheView(server: TestServer) async throws {
        try await withViews(server) { connection, introspector in
            try await run(["CREATE VIEW joined AS SELECT o.total, c.name FROM orders o JOIN sales.customers c ON c.id = o.id"], on: connection)
            let joined = try await introspector.columns(ofView: view("joined"))
            #expect(joined == ViewColumns(placed: [("total", column("orders", "total")), ("name", column("customers", "name", schema: "sales"))]))
        }
    }

    /// Without `sp_refreshview` the view keeps its names and returns the
    /// columns that stand in their places now, which is what the server says.
    @Test(arguments: TestServer.sqlServerFamily)
    func theSourcesOfAnOldStarAreWhatTheViewReturns(server: TestServer) async throws {
        try await withViews(server) { connection, introspector in
            try await run([
                "CREATE TABLE wide (a int, b int, c int)", "CREATE VIEW star AS SELECT * FROM wide", "ALTER TABLE wide DROP COLUMN a",
                "ALTER TABLE wide ADD d int",
            ], on: connection)
            let star = try await introspector.columns(ofView: view("star"))
            #expect(["a", "b", "c"].map { star.origin(of: $0) } == ["b", "c", "d"].map { column("wide", $0) })
        }
    }

    /// `broken` divides by zero when it is run.
    @Test(arguments: TestServer.sqlServerFamily)
    func noStatementOfTheViewIsRun(server: TestServer) async throws {
        try await withViews(server) { _, introspector in
            let heard = try await statementsHeard {
                let broken = try await introspector.columns(ofView: view("broken"))
                #expect(broken.origin(of: "id") == column("orders", "id") && broken.origin(of: "never") == .noSingleColumn)
            }
            #expect(heard == [SQLServerIntrospector.limited(SQLServerIntrospector.viewColumnsSQL(of: view("broken")), to: 3_000)])
        }
    }

    /// One owner has the view and the table, so SELECT on the view can be
    /// enough. Where it is not, the missing right is the reason.
    @Test(arguments: TestServer.sqlServerFamily)
    func aMissingRightOnTheTableIsSaid(server: TestServer) async throws {
        try await withViews(server) { connection, introspector in
            try await run(["EXECUTE AS USER = 'viewer'"], on: connection)
            let allowed = try await introspector.columns(ofView: view("v1"))
            let refused = try await introspector.columns(ofView: view("v2"))
            try await run(["REVERT"], on: connection)
            #expect(allowed.origin(of: "amount") == column("orders", "total") || allowed == ViewColumns(gap: .missingRight(nil)))
            #expect(refused == ViewColumns(gap: .missingRight(nil)))
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aViewThatIsGoneHasAReason(server: TestServer) async throws {
        try await withViews(server) { _, introspector in
            let gone = try await introspector.columns(ofView: view("gone"))
            #expect(gone == ViewColumns(gap: .failed(code: "208")))
        }
    }
}
