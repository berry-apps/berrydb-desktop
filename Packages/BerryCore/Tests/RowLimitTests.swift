import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

private func dialect(_ driver: DriverID) -> any SQLDialect {
    switch driver {
    case .sqlserver: SQLServerDialect()
    case .mysql: MySQLDialect()
    case .postgres: PostgresDialect()
    default: SQLiteDialect()
    }
}

private func limited(_ sql: String, _ driver: DriverID) -> String {
    QueryService.applyAutoLimitIfNeeded(sql, dialect: dialect(driver), driver: driver, limit: 2)
}

/// Runs `reads` on a table of five rows under a limit of two and compares the
/// number of rows each returns. `{t}` stands for the table, `{c}` for a copy
/// that a statement can make.
private func check(_ config: ConnectionConfig, reads: [(sql: String, rows: Int)]) async throws {
    let manager = ConnectionManager()
    let session = try await manager.open(config)
    let table = "berry_limit_\(UUID().uuidString.prefix(8).lowercased())"
    func rows(_ sql: String, limit: Int?) async throws -> Int {
        let sql = sql.replacingOccurrences(of: "{t}", with: table).replacingOccurrences(of: "{c}", with: table + "_copy")
        var count = 0
        for try await event in QueryService.execute(
            sql, on: session, autoLimit: limit, recordHistory: false, dangerPreconfirmed: true
        ) {
            if case .rows(let batch) = event { count += batch.count }
        }
        return count
    }
    do {
        _ = try await rows("CREATE TABLE {t} (id int NOT NULL PRIMARY KEY, a int)", limit: nil)
        _ = try await rows("INSERT INTO {t} VALUES (1, 1), (2, 2), (3, 3), (4, 4), (5, 5)", limit: nil)
        for read in reads {
            do {
                #expect(try await rows(read.sql, limit: 2) == read.rows, "\(read.sql)")
            } catch {
                Issue.record(error, "\(read.sql)")
            }
        }
    } catch {
        Issue.record(error)
    }
    for name in ["{t}", "{c}"] { _ = try? await rows("DROP TABLE \(name)", limit: nil) }
    await manager.close(session.id)
}

private func config(_ driver: DriverID, _ server: TestServer) -> ConnectionConfig {
    ConnectionConfig(
        driver: driver, name: server.label, host: server.host, port: server.port,
        username: server.username, password: server.password, database: server.database
    )
}

@Suite("Row limit and the statement")
struct RowLimitTests {
    @Test(arguments: [
        "SELECT TOP 10 * FROM t", "SELECT DISTINCT TOP (5) PERCENT a FROM t ORDER BY a",
        "SELECT * FROM t ORDER BY id OFFSET 10 ROWS", "SELECT * FROM t ORDER BY id OFFSET (1) ROW FETCH NEXT 1 ROW ONLY",
        "SELECT * FROM t FOR JSON PATH", "SELECT * FROM t ORDER BY id FOR XML AUTO", "SELECT * FROM t OPTION (RECOMPILE)",
        "SELECT * INTO copy FROM t", "SELECT NEXT VALUE FOR s", "SELECT DISTINCT a FROM t",
        "SELECT a FROM t UNION ALL SELECT a FROM u", "SELECT a FROM t EXCEPT SELECT a FROM u",
        "SELECT ROW_NUMBER() OVER (ORDER BY id) FROM t",
        "WITH x AS (SELECT * FROM t) UPDATE x SET a = 1", "WITH x AS (SELECT * FROM t) DELETE FROM x",
        "WITH x AS (SELECT 1 AS a) INSERT INTO t SELECT a FROM x",
        "WITH x AS (SELECT 1 AS a) MERGE t USING x ON t.a = x.a WHEN MATCHED THEN DELETE;",
    ])
    func sqlServerGetsTheseAsWritten(_ sql: String) {
        #expect(limited(sql, .sqlserver) == sql)
    }

    @Test(arguments: [
        "SELECT * FROM t", "SELECT a AS [top], t.[into] FROM t", "SELECT * FROM (SELECT TOP 5 * FROM t) q",
        "SELECT COUNT(DISTINCT a) FROM t", "SELECT * FROM t WHERE a IS DISTINCT FROM b",
        "WITH x AS (SELECT * FROM t) SELECT * FROM x",
        "WITH x AS (SELECT REPLACE(a, 'x', 'y') AS a FROM t) SELECT * FROM x",
    ])
    func sqlServerGetsALimit(_ sql: String) {
        #expect(limited(sql, .sqlserver) == "\(sql) ORDER BY (SELECT NULL) OFFSET 0 ROWS FETCH NEXT 2 ROWS ONLY")
    }

    @Test(arguments: ["SELECT DISTINCT a FROM t ORDER BY a", "SELECT a FROM t UNION SELECT a FROM u ORDER\nBY a"])
    func sqlServerGetsALimitInTheOrderOfTheStatement(_ sql: String) {
        #expect(limited(sql, .sqlserver) == "\(sql) OFFSET 0 ROWS FETCH NEXT 2 ROWS ONLY")
    }

    @Test(arguments: [
        (DriverID.mysql, "SELECT * FROM t FOR UPDATE SKIP LOCKED"), (.mysql, "SELECT * FROM t FOR SHARE"),
        (.mysql, "SELECT * FROM t LOCK IN SHARE MODE"), (.mysql, "SELECT a FROM t INTO @v"),
        (.mysql, "SELECT * INTO OUTFILE 'x' FROM t"), (.mysql, "SELECT * FROM t FETCH FIRST 3 ROWS ONLY"),
        (.mysql, "WITH x AS (SELECT 1 AS a) UPDATE t SET a = 1 WHERE a IN (SELECT a FROM x)"),
        (.sqlite, "WITH x AS (SELECT 1 AS a) DELETE FROM t WHERE a IN (SELECT a FROM x)"),
        (.sqlite, "WITH x AS (SELECT 1 AS a) REPLACE INTO t SELECT a FROM x"),
        (.postgres, "WITH x AS (UPDATE t SET a = 1 RETURNING *) SELECT * FROM x"),
        (.postgres, "SELECT * FROM t FETCH FIRST ROW ONLY"), (.postgres, "SELECT * INTO copy FROM t"),
        (.postgres, "SELECT 'open"),
    ])
    func theOtherEnginesGetTheseAsWritten(_ driver: DriverID, _ sql: String) {
        #expect(limited(sql, driver) == sql)
    }

    @Test(arguments: [
        (DriverID.postgres, "SELECT * FROM t OFFSET 5"), (.postgres, "SELECT * FROM t FOR UPDATE"),
        (.mysql, "SELECT * FROM t FORCE INDEX FOR ORDER BY (PRIMARY)"),
        (.mysql, "SELECT 'it\\'s into' FROM t"), (.mysql, "SELECT `into` FROM t"),
        (.sqlite, "SELECT \"into\", 'fetch first' FROM t /* into */ WHERE a"),
        (.sqlite, "WITH x AS (SELECT REPLACE(a, 'x', 'y') AS a FROM t) SELECT * FROM x"),
    ])
    func theOtherEnginesGetALimit(_ driver: DriverID, _ sql: String) {
        #expect(limited(sql, driver) == sql + " LIMIT 2")
    }

    @Test func aCommentAtTheEndDoesNotSwallowTheLimit() {
        #expect(limited("SELECT * FROM t -- into", .sqlite) == "SELECT * FROM t -- into\nLIMIT 2")
        #expect(limited("SELECT * FROM t # note\n;", .mysql) == "SELECT * FROM t # note\nLIMIT 2;")
    }

    /// Sent without a limit, a statement still shows no more rows than the
    /// limit, unless it names a number itself or its rows are the parts of one
    /// text.
    @Test(arguments: [
        ("SELECT DISTINCT a FROM t", 2), ("SELECT * FROM t ORDER BY a OFFSET 1 ROWS", 2), ("SELECT TOP 5 * FROM t", 5),
        ("EXEC list", 5), ("SELECT a FROM t FOR JSON PATH", 5), ("SELECT a FROM t ORDER BY a FOR XML AUTO", 5),
    ])
    func rowsPastTheLimitAreDropped(_ sql: String, _ count: Int) async throws {
        let rows: [[BerryValue]] = (0..<5).map { [.int($0)] }
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .sqlserver, name: "recorded"),
            connection: RecordedConnection(replies: [.rows(sql, columns: ["a"], rows: rows)]),
            capabilities: Capabilities(), dialect: SQLServerDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        var read: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: 2, recordHistory: false) {
            if case .rows(let batch) = event { read += batch }
        }
        #expect(read == Array(rows.prefix(count)))
    }

    /// The SQLite of macOS takes a LIMIT after an UPDATE and leaves the other
    /// rows unchanged.
    @Test func everyRowIsChangedOnSQLite() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        try await check(.sqlite(path: ":memory:"), reads: [
            ("SELECT * FROM {t}", 2), ("WITH x AS (SELECT 0 AS a) UPDATE {t} SET a = (SELECT a FROM x)", 0),
            ("SELECT * FROM {t} WHERE a = 0 LIMIT 9", 5),
        ])
    }
}

@Suite("Row limit on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerRowLimitTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func statementsRunAsMeant(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await check(config(.sqlserver, server), reads: [
            ("SELECT * FROM {t}", 2), ("SELECT * FROM {t} ORDER BY id DESC;", 2),
            ("SELECT TOP 3 * FROM {t}", 3), ("SELECT TOP 3 * FROM {t} ORDER BY id", 3),
            ("SELECT * FROM (SELECT TOP 3 * FROM {t}) q", 2), ("SELECT * FROM {t} ORDER BY id OFFSET 1 ROWS", 2),
            ("SELECT * FROM {t} ORDER BY id OFFSET 1 ROWS FETCH NEXT 3 ROWS ONLY", 3),
            ("SELECT ROW_NUMBER() OVER (ORDER BY id) FROM {t}", 2), ("SELECT DISTINCT a FROM {t}", 2),
            ("SELECT DISTINCT a FROM {t} ORDER BY a", 2), ("SELECT a FROM {t} UNION SELECT a FROM {t}", 2),
            ("SELECT a FROM {t} UNION SELECT a FROM {t} ORDER BY a", 2), ("SELECT a FROM {t} EXCEPT SELECT 1", 2),
            ("SELECT * FROM {t} OPTION (RECOMPILE)", 2), ("SELECT * FROM {t} FOR JSON PATH", 1),
            ("SELECT * FROM {t} FOR XML AUTO", 1), ("SELECT COUNT(DISTINCT a) FROM {t}", 1), ("SELECT 1", 1),
            ("WITH x AS (SELECT * FROM {t}) SELECT * FROM x", 2), ("SELECT * INTO {c} FROM {t}", 0),
            ("SELECT TOP 9 * FROM {c}", 5), ("WITH x AS (SELECT * FROM {t}) UPDATE x SET a = 0", 0),
            ("SELECT TOP 9 * FROM {t} WHERE a = 0", 5), ("WITH x AS (SELECT * FROM {t}) DELETE FROM x", 0),
            ("SELECT * FROM {t}", 0),
        ])
    }

    /// The server sends about 2,000 characters in each row.
    @Test(arguments: TestServer.sqlServerFamily)
    func aLongJSONTextArrivesWhole(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(config(.sqlserver, server))
        var parts: [String] = []
        do {
            let sql = "SELECT REPLICATE('x', 8000) AS v FROM (VALUES (1), (2), (3)) n (i) FOR JSON PATH"
            for try await event in QueryService.execute(sql, on: session, autoLimit: 2, recordHistory: false) {
                guard case .rows(let batch) = event else { continue }
                for case .text(let part)? in batch.map(\.first) { parts.append(part) }
            }
        } catch {
            Issue.record(error)
        }
        await manager.close(session.id)
        #expect(parts.count > 2)
        let objects = try JSONDecoder().decode([[String: String]].self, from: Data(parts.joined().utf8))
        #expect(objects.map { $0["v"]?.count } == [8000, 8000, 8000])
    }
}

@Suite("Row limit on Postgres", .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresRowLimitTests {
    @Test(arguments: TestServer.postgresFamily)
    func statementsRunAsMeant(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await check(config(.postgres, server), reads: [
            ("SELECT * FROM {t}", 2), ("SELECT * FROM {t} -- note", 2), ("SELECT * FROM {t} OFFSET 1", 2),
            ("SELECT * FROM {t} FOR UPDATE", 2),
            ("SELECT * FROM {t} FETCH FIRST 3 ROWS ONLY", 3), ("SELECT DISTINCT a FROM {t}", 2),
            ("SELECT * INTO {c} FROM {t}", 0), ("SELECT * FROM {c} LIMIT ALL", 5),
            ("WITH x AS (SELECT 0 AS a) UPDATE {t} SET a = x.a FROM x", 0), ("SELECT * FROM {t} WHERE a = 0 LIMIT 9", 5),
            ("WITH x AS (UPDATE {t} SET a = 7 RETURNING *) SELECT * FROM x", 2),
            ("SELECT * FROM {t} WHERE a = 7 LIMIT 9", 5),
        ])
    }
}

@Suite("Row limit on MySQL", .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLRowLimitTests {
    @Test(arguments: TestServer.mysqlFamily)
    func statementsRunAsMeant(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        var reads: [(sql: String, rows: Int)] = [
            ("SELECT * FROM {t}", 2), ("SELECT 'it\\'s into' FROM {t}", 2), ("SELECT * FROM {t} FOR UPDATE", 2),
            ("SELECT * FROM {t} LOCK IN SHARE MODE", 2), ("SELECT * FROM {t} UNION SELECT * FROM {t}", 2),
            ("SELECT * FROM {t} FORCE INDEX FOR ORDER BY (PRIMARY)", 2),
            ("SELECT a FROM {t} WHERE id = 1 INTO @v", 0),
        ]
        if server.label.contains("MARIADB") {
            reads.append(("SELECT * FROM {t} FETCH FIRST 3 ROWS ONLY", 3))
        } else {
            reads.append(("SELECT * FROM {t} FOR SHARE", 2))
            reads.append(("WITH x AS (SELECT 0 AS a) UPDATE {t} SET a = 0 WHERE (SELECT a FROM x) = 0", 0))
            reads.append(("SELECT * FROM {t} WHERE a = 0 LIMIT 9", 5))
        }
        try await check(config(.mysql, server), reads: reads)
    }
}
