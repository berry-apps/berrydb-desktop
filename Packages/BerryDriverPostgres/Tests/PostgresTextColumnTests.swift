import BerryDriverKit
import BerryDriverTestKit
import Foundation
import PostgresNIO
import Testing

@testable import BerryDriverPostgres

@Suite("Postgres columns without a binary form")
struct PostgresTextColumnTests {
    @Test(arguments: [
        ("SELECT * FROM pg_class", true), ("select RELACL from t", true), ("TABLE pg_proc", true),
        ("SELECT * FROM orders", false), ("SELECT pid FROM pg_stat_activity", false),
    ])
    func onlyAStatementOfTheCatalogIsAskedAbout(sql: String, isAsked: Bool) {
        #expect(PostgresTextColumns.mayBeNeeded(by: sql) == isAsked)
    }

    @Test(arguments: ["SELECT 1", "SELECT 1;", " SELECT 1 ; ;\n", "SELECT 1; -- all;", "SELECT 1;/* a; * */ -- b\n"])
    func whatFollowsTheStatementIsLeftOut(sql: String) {
        #expect(PostgresTextColumns.question(about: sql) == "SELECT * FROM (SELECT 1\n) AS berrydb_rows LIMIT 0")
    }

    /// Two columns can have one name, and a comment can end the statement.
    @Test func theStatementIsTheTableOfAnother() {
        let columns: [(name: String, type: PostgresDataType)] = [("a", .int4), ("a", .aclitemArray), ("x\"y", .aclitem)]
        let cast = PostgresTextColumns(
            of: " SELECT 1 -- all;\n;", columns: columns, asText: [PostgresDataType.aclitemArray.rawValue, PostgresDataType.aclitem.rawValue]
        )
        #expect(cast.sql == """
            SELECT c0 AS "a", c1::text AS "a", c2::text AS "x""y" FROM (SELECT 1 -- all
            ) AS berrydb_rows(c0, c1, c2)
            """)
        #expect(cast.columns.map(\.name) == ["a", "a", "x\"y"])
        #expect(cast.columns.map(\.declaredType) == columns.map { String(describing: $0.type) })
    }
}

@Suite("Postgres columns without a binary form, on a server", .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresTextColumnServerTests {
    private struct Rows {
        var columns: [ColumnMeta] = []
        var values: [[BerryValue]] = []
    }

    private func read(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> Rows {
        var rows = Rows()
        for try await event in stream {
            switch event {
            case .columns(let columns): rows.columns = columns
            case .rows(let batch): rows.values += batch
            case .complete: break
            }
        }
        return rows
    }

    private func with(_ server: TestServer, _ body: (PostgresDriverConnection) async throws -> Void) async throws {
        let connection = try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "text", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        ))
        do { try await body(connection) } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    /// Every table and view of the catalog, read by the editor and by the
    /// assistant, so that a type a later server adds is noticed. One view asks
    /// the hardware for its memory nodes and fails where there are none.
    @Test(arguments: TestServer.postgresFamily)
    func everyCatalogTableIsRead(server: TestServer) async throws {
        try await with(server) { connection in
            _ = try await read(connection.execute("CREATE TABLE IF NOT EXISTS shared_rights (id int)"))
            _ = try await read(connection.execute("GRANT SELECT ON shared_rights TO PUBLIC"))
            let names = try await read(connection.execute(
                "SELECT relname FROM pg_class WHERE relnamespace = 'pg_catalog'::regnamespace AND relkind IN ('r', 'v') AND relname <> 'pg_shmem_allocations_numa' ORDER BY 1"
            )).values.compactMap { $0[0].displayString }
            #expect(names.count > 100)
            for name in names {
                do {
                    _ = try await read(connection.execute("SELECT * FROM pg_catalog.\(name)"))
                    _ = try await read(connection.executeReadOnly("SELECT * FROM pg_catalog.\(name) LIMIT 20", timeout: .seconds(60)))
                } catch { Issue.record("\(name): \(error)") }
            }
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func privilegesReadAsTheServerPrintsThem(server: TestServer) async throws {
        try await with(server) { connection in
            let sql = "SELECT *, relacl::text AS printed FROM pg_class ORDER BY oid FETCH FIRST 900 ROWS ONLY"
            for rows in [
                try await read(connection.execute(sql)), try await read(connection.executeReadOnly(sql, timeout: .seconds(60))),
            ] {
                let column = try #require(rows.columns.firstIndex { $0.name == "relacl" })
                #expect(rows.columns[column].declaredType == String(describing: PostgresDataType.aclitemArray))
                #expect(rows.columns[0].declaredType == String(describing: PostgresDataType.oid))
                #expect(rows.values.count > 300)
                #expect(rows.values.contains { !$0[column].isNull })
                for row in rows.values { #expect(row[column] == row[row.count - 1]) }
            }
            let bound = try await read(connection.executeReadOnly(
                "SELECT datacl, $1::int AS n FROM pg_database WHERE datname = $2",
                parameters: [.int(7), .text("template1")], timeout: .seconds(60)
            ))
            #expect(bound.values.count == 1 && bound.values[0][1] == .int(7) && !bound.values[0][0].isNull)
        }
    }

    /// The statement gives no sign of the type, so the server refuses it
    /// first. It takes effect once.
    @Test(arguments: TestServer.postgresFamily)
    func aRefusedStatementIsSentAgain(server: TestServer) async throws {
        try await with(server) { connection in
            for sql in [
                "DROP TABLE IF EXISTS books", "CREATE EXTENSION IF NOT EXISTS isn", "CREATE EXTENSION IF NOT EXISTS seg",
                "CREATE TABLE books (id int, code seg, codes seg[])",
                "INSERT INTO books VALUES (1, '1 .. 2', NULL), (2, NULL, ARRAY['3 .. 4'::seg])",
            ] { _ = try await read(connection.execute(sql)) }
            for rows in [
                try await read(connection.execute("SELECT * FROM books ORDER BY id; -- all")),
                try await read(connection.executeReadOnly("SELECT * FROM books ORDER BY id", timeout: .seconds(60))),
            ] {
                #expect(rows.columns.map(\.name) == ["id", "code", "codes"])
                #expect(rows.values == [[.int(1), .text("1 .. 2"), .null], [.int(2), .null, .text("{\"3 .. 4\"}")]])
            }
            _ = try await read(connection.execute("DROP TABLE books"))
        }
    }

    /// Asking about the columns neither runs the statement nor harms the
    /// user's transaction, also when the statement is wrong.
    @Test(arguments: TestServer.postgresFamily)
    func anOpenTransactionGoesOn(server: TestServer) async throws {
        try await with(server) { connection in
            _ = try await read(connection.execute("BEGIN"))
            _ = try await read(connection.execute("CREATE TEMP SEQUENCE counted"))
            let first = try await read(connection.execute("SELECT nextval('counted'), relacl FROM pg_class WHERE relname = 'pg_class'"))
            #expect(first.values.map { $0[0] } == [.int(1)])
            _ = try await read(connection.execute("CREATE TEMP TABLE acl_notes (id int)"))
            _ = try await read(connection.execute("INSERT INTO acl_notes VALUES (1)"))
            #expect(try await read(connection.execute("SELECT * FROM acl_notes")).values == [[.int(1)]])
            #expect(await connection.probeTransactionState() == .open)
            do {
                _ = try await read(connection.execute("SELECT relacl, nmae FROM pg_class"))
                Issue.record("not refused")
            } catch DriverError.queryFailed(_, _, let fields) {
                #expect(fields?.code == "42703" && fields?.place == .scalar(16))
            }
            _ = try await read(connection.execute("ROLLBACK"))
        }
    }

    /// A stop finds the statement by the text the server has.
    @Test(arguments: TestServer.postgresFamily)
    func aCastStatementIsStopped(server: TestServer) async throws {
        try await with(server) { connection in
            try await with(server) { observer in
                let pid = try #require(connection.debugBackendPID)
                async let stopped = read(connection.execute("SELECT relacl, pg_sleep(600) FROM pg_class"))
                let running = "SELECT 1 FROM pg_stat_activity WHERE pid = \(pid) AND state = 'active' AND query LIKE 'SELECT c0::text%'"
                do {
                    try await until { (try? await read(observer.execute(running)))?.values.isEmpty == false }
                } catch {
                    connection.cancelCurrentQuery()
                    throw error
                }
                connection.cancelCurrentQuery()
                do {
                    _ = try await stopped
                    Issue.record("not stopped")
                } catch DriverError.cancelled {}
            }
        }
    }
}
