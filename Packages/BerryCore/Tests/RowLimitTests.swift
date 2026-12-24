import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

private func limited(_ sql: String, _ driver: DriverID) -> LimitedStatement {
    let dialect: any SQLDialect = switch driver {
    case .sqlserver: SQLServerDialect()
    case .mysql: MySQLDialect()
    case .postgres: PostgresDialect()
    default: SQLiteDialect()
    }
    return QueryService.limited(sql, dialect: dialect, driver: driver, limit: 2)
}

/// What the servers do with these statements and a limit after them is
/// checked by the suites below.
@Suite("Row limit and the statement")
struct RowLimitTests {
    @Test(arguments: [
        "SELECT TOP 10 * FROM t", "SELECT DISTINCT TOP (5) PERCENT a FROM t ORDER BY a",
        "SELECT * FROM t ORDER BY id OFFSET 10 ROWS", "SELECT * FROM t ORDER BY id OFFSET (1) ROW FETCH NEXT 1 ROW ONLY",
        "SELECT * FROM t FOR JSON PATH", "SELECT * FROM t ORDER BY id FOR XML AUTO", "SELECT * FROM t OPTION (RECOMPILE)",
        "SELECT * INTO copy FROM t", "SELECT NEXT VALUE FOR s", "SELECT a FROM t UNION ALL SELECT a FROM u",
        "SELECT DISTINCT a FROM t UNION ALL SELECT a FROM u",
        "WITH x AS (SELECT * FROM t) UPDATE x SET a = 1", "WITH x AS (SELECT * FROM t) DELETE FROM x",
        "WITH x AS (SELECT 1 AS a) INSERT INTO t SELECT a FROM x",
        "WITH x AS (SELECT 1 AS a) MERGE t USING x ON t.a = x.a WHEN MATCHED THEN DELETE;",
        "SELECT * FROM t SELECT * FROM u",
    ])
    func sqlServerGetsTheseAsWritten(_ sql: String) {
        #expect(limited(sql, .sqlserver).sql == sql)
        #expect(limited(sql, .sqlserver).addedLimit == nil)
    }

    @Test(arguments: [
        "SELECT * FROM t", "SELECT a AS [top], t.[offset] FROM t", "SELECT limit FROM t",
        "SELECT * FROM (SELECT TOP 5 * FROM t) q", "SELECT ROW_NUMBER() OVER (ORDER BY id) FROM t",
        "SELECT * FROM (SELECT DISTINCT a FROM t) q", "SELECT COUNT(DISTINCT a) FROM t",
        "SELECT * FROM t FOR SYSTEM_TIME ALL", "WITH x AS (SELECT * FROM t) SELECT * FROM x",
        "SELECT * FROM t WHERE a IS DISTINCT FROM b", "SELECT t.a FROM t INNER MERGE JOIN u ON t.a = u.a",
        "SELECT * FROM call", "SELECT [grant] FROM t", "SELECT next, value FROM t", "SELECT offset, rows FROM t",
    ])
    func sqlServerGetsALimitInAnyOrder(_ sql: String) {
        #expect(limited(sql, .sqlserver).sql == "\(sql) ORDER BY (SELECT NULL) OFFSET 0 ROWS FETCH NEXT 2 ROWS ONLY")
        #expect(limited(sql, .sqlserver).addedLimit == 2)
    }

    /// These compare whole rows, so the first column can be sorted by.
    @Test(arguments: [
        "SELECT DISTINCT a FROM t", "SELECT a FROM t UNION SELECT a FROM u", "SELECT a FROM t EXCEPT SELECT a FROM u",
        "SELECT a FROM t INTERSECT SELECT a FROM u", "WITH x AS (SELECT * FROM t) SELECT DISTINCT a FROM x",
    ])
    func sqlServerGetsALimitByTheFirstColumn(_ sql: String) {
        #expect(limited(sql, .sqlserver).sql == "\(sql) ORDER BY 1 OFFSET 0 ROWS FETCH NEXT 2 ROWS ONLY")
    }

    @Test(arguments: [
        "SELECT offset FROM t ORDER BY offset", "SELECT DISTINCT a FROM t ORDER BY a",
        "SELECT a FROM t UNION SELECT a FROM u ORDER BY a",
    ])
    func sqlServerGetsALimitInTheOrderOfTheStatement(_ sql: String) {
        #expect(limited(sql, .sqlserver).sql == "\(sql) OFFSET 0 ROWS FETCH NEXT 2 ROWS ONLY")
    }

    /// The result keeps no more rows than a limit that could not be added,
    /// unless the statement bounds them itself or its rows are the parts of
    /// one text.
    @Test(arguments: [
        (DriverID.sqlserver, "SELECT a FROM t UNION ALL SELECT a FROM u", 2),
        (.sqlserver, "SELECT * FROM t OPTION (RECOMPILE)", 2), (.sqlserver, "SELECT * FROM t ORDER BY a OFFSET 1 ROWS", 2),
        (.sqlserver, "SELECT TOP 5 * FROM t", nil), (.sqlserver, "SELECT * FROM t FOR JSON PATH", nil),
        (.sqlserver, "SELECT * FROM t FOR XML AUTO", nil), (.sqlserver, "EXEC list", nil), (.sqlserver, "SELECT * FROM t", nil),
        (.sqlserver, "SELECT * FROM t ORDER BY a OFFSET 1 ROWS FETCH NEXT 5 ROWS ONLY", nil),
        (.mysql, "SELECT * FROM t FOR UPDATE", 2), (.mysql, "SELECT * FROM t LIMIT 5 FOR UPDATE", nil),
        (.postgres, "SELECT * FROM t LIMIT 5", nil), (.postgres, "SELECT * FROM t FETCH FIRST 5 ROWS ONLY", nil),
        (.sqlite, "PRAGMA table_info(t)", nil),
    ] as [(DriverID, String, Int?)])
    func aLimitThatCannotBeAddedBoundsTheResult(_ driver: DriverID, _ sql: String, _ rows: Int?) {
        #expect(limited(sql, driver).rowsToKeep == rows)
    }

    @Test(arguments: [
        (DriverID.mysql, "SELECT * FROM t FOR UPDATE SKIP LOCKED"), (.mysql, "SELECT * FROM t FOR SHARE"),
        (.mysql, "SELECT * FROM t LOCK IN SHARE MODE"), (.mysql, "SELECT * FROM t PROCEDURE ANALYSE()"),
        (.mysql, "SELECT a FROM t INTO @v"), (.mysql, "SELECT * INTO OUTFILE 'x' FROM t"),
        (.mysql, "SELECT * FROM t FETCH FIRST 3 ROWS ONLY"), (.mysql, "SELECT * FROM t ORDER BY a OFFSET 1 ROWS"),
        (.mysql, "WITH x AS (SELECT 1 AS a) UPDATE t SET a = 1 WHERE a IN (SELECT a FROM x)"),
        (.sqlite, "WITH x AS (SELECT 1 AS a) DELETE FROM t WHERE a IN (SELECT a FROM x)"),
        (.postgres, "SELECT * FROM t FETCH FIRST ROW ONLY"), (.postgres, "SELECT * INTO copy FROM t"),
        (.postgres, "SELECT * FROM t LIMIT ALL"), (.postgres, "SELECT 'open"),
        (.mysql, "WITH x AS (SELECT 1 AS a) /*!99999 SELECT 1 */ DELETE FROM t"),
    ])
    func theOtherEnginesGetTheseAsWritten(_ driver: DriverID, _ sql: String) {
        #expect(limited(sql, driver).sql == sql)
    }

    @Test(arguments: [
        (DriverID.postgres, "SELECT * FROM t OFFSET 5"), (.postgres, "SELECT * FROM t FOR UPDATE"),
        (.postgres, "WITH x AS (UPDATE t SET a = 1 RETURNING *) SELECT * FROM x"),
        (.postgres, "SELECT a AS limit, t.into FROM t"), (.postgres, "SELECT comment, start, load FROM t"),
        (.postgres, "SELECT * FROM call"), (.sqlite, "SELECT id, grant FROM t"), (.mysql, "SELECT merge FROM t"),
        (.mysql, "SELECT /*!40001 SQL_NO_CACHE */ * FROM t"),
        (.mysql, "SELECT * FROM t FORCE INDEX FOR ORDER BY (PRIMARY)"), (.mysql, "SELECT NEXT VALUE FOR s"),
        (.mysql, "SELECT 'it\\'s; limit' FROM t"), (.mysql, "SELECT `limit` FROM t"),
        (.sqlite, "SELECT * FROM (SELECT * FROM t LIMIT 5)"), (.sqlite, "SELECT ';' FROM t /* limit */ WHERE a"),
        (.sqlite, "-- newest first\nSELECT * FROM t"),
    ])
    func theOtherEnginesGetALimit(_ driver: DriverID, _ sql: String) {
        #expect(limited(sql, driver).sql == sql + " LIMIT 2")
    }

    @Test func aCommentAtTheEndDoesNotSwallowTheLimit() {
        #expect(limited("SELECT * FROM t -- note", .postgres).sql == "SELECT * FROM t -- note\nLIMIT 2")
        #expect(limited("SELECT * FROM t # note\n;", .mysql).sql == "SELECT * FROM t # note\nLIMIT 2;")
        #expect(limited("SELECT * FROM t; -- note", .sqlite).sql == "SELECT * FROM t LIMIT 2; -- note")
    }

    /// The SQLite of macOS takes a LIMIT after an UPDATE and leaves the other
    /// rows unchanged.
    @Test func everyRowIsChangedOnSQLite() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        try await check(.sqlite(path: ":memory:"), reads: [
            ("SELECT * FROM {t} -- note", 2), ("SELECT * FROM (SELECT * FROM {t} LIMIT 3)", 2),
            ("WITH x AS (SELECT 0 AS a) UPDATE {t} SET a = (SELECT a FROM x)", 0),
            ("SELECT * FROM {t} WHERE a = 0 LIMIT 9", 5),
        ])
    }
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
        for try await event in QueryService.execute(sql, on: session, autoLimit: limit, recordHistory: false) {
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

@Suite("Row limit on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerRowLimitTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func statementsRunAsMeant(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await check(config(.sqlserver, server), reads: [
            ("SELECT * FROM {t}", 2), ("SELECT * FROM {t} -- note", 2), ("SELECT * FROM {t} ORDER BY id DESC;", 2),
            ("SELECT TOP 3 * FROM {t}", 3), ("SELECT TOP 3 * FROM {t} ORDER BY id", 3),
            ("SELECT * FROM (SELECT TOP 3 * FROM {t}) q", 2), ("SELECT * FROM {t} ORDER BY id OFFSET 1 ROWS", 4),
            ("SELECT * FROM {t} ORDER BY id OFFSET 1 ROWS FETCH NEXT 3 ROWS ONLY", 3),
            ("SELECT ROW_NUMBER() OVER (ORDER BY id) FROM {t}", 2), ("SELECT DISTINCT a FROM {t}", 2),
            ("SELECT DISTINCT a FROM {t} ORDER BY a", 2), ("SELECT a FROM {t} UNION SELECT a FROM {t}", 2),
            ("SELECT a FROM {t} UNION SELECT a FROM {t} ORDER BY a", 2), ("SELECT * FROM {t} OPTION (RECOMPILE)", 5),
            ("SELECT a FROM {t} EXCEPT SELECT 9", 2), ("SELECT a FROM {t} INTERSECT SELECT a FROM {t}", 2),
            ("SELECT a FROM {t} UNION ALL SELECT a FROM {t}", 10), ("SELECT DISTINCT a + 1 FROM {t}", 2),
            ("SELECT DISTINCT a, a FROM {t}", 2), ("SELECT DISTINCT 1, a FROM {t}", 2), ("SELECT DISTINCT 'x', a FROM {t}", 2),
            ("SELECT DISTINCT NULL, a FROM {t}", 2), ("SELECT * FROM {t} WHERE a IS DISTINCT FROM 1", 2),
            ("SELECT l.a FROM {t} l INNER MERGE JOIN {t} r ON l.id = r.id", 2),
            ("SELECT * FROM {t} FOR JSON PATH", 1), ("SELECT COUNT(DISTINCT a) FROM {t}", 1), ("SELECT 1", 1),
            ("WITH x AS (SELECT * FROM {t}) SELECT * FROM x", 2), ("SELECT * INTO {c} FROM {t}", 0),
            ("SELECT * FROM {c} OPTION (RECOMPILE)", 5), ("WITH x AS (SELECT * FROM {t}) UPDATE x SET a = 0", 0),
            ("SELECT * FROM {t} WHERE a = 0 OPTION (RECOMPILE)", 5),
        ])
    }
}

@Suite("Row limit on Postgres", .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresRowLimitTests {
    @Test(arguments: TestServer.postgresFamily)
    func statementsRunAsMeant(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await check(config(.postgres, server), reads: [
            ("SELECT * FROM {t}", 2), ("SELECT * FROM {t} -- note", 2), ("SELECT * FROM {t} WHERE 'limit;' <> ''", 2),
            ("SELECT * FROM {t} OFFSET 1", 2), ("SELECT * FROM {t} FOR UPDATE", 2),
            ("SELECT * FROM {t} FETCH FIRST 3 ROWS ONLY", 3), ("SELECT * FROM (SELECT * FROM {t} LIMIT 3) q", 2),
            ("SELECT * INTO {c} FROM {t}", 0), ("SELECT * FROM {c} LIMIT ALL", 5),
            ("WITH x AS (SELECT 0 AS a) UPDATE {t} SET a = x.a FROM x", 0), ("SELECT * FROM {t} WHERE a = 0 LIMIT ALL", 5),
        ])
    }
}

@Suite("Row limit on MySQL", .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLRowLimitTests {
    @Test(arguments: TestServer.mysqlFamily)
    func statementsRunAsMeant(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        var reads: [(sql: String, rows: Int)] = [
            ("SELECT * FROM {t}", 2), ("SELECT * FROM {t} -- note", 2), ("SELECT * FROM {t} # note", 2),
            ("SELECT 'it\\'s; limit' FROM {t}", 2), ("SELECT * FROM {t} FOR UPDATE", 5),
            ("SELECT * FROM {t} LOCK IN SHARE MODE", 5), ("SELECT * FROM (SELECT * FROM {t} LIMIT 3) q", 2),
            ("SELECT * FROM {t} UNION SELECT * FROM {t}", 2), ("SELECT * FROM {t} FORCE INDEX FOR ORDER BY (PRIMARY)", 2),
        ]
        if server.label.contains("MARIADB") {
            reads.append(("SELECT * FROM {t} FETCH FIRST 3 ROWS ONLY", 3))
            reads.append(("SELECT * FROM {t} PROCEDURE ANALYSE()", 2))
        } else {
            reads.append(("SELECT * FROM {t} FOR SHARE", 5))
            reads.append(("WITH x AS (SELECT 0 AS a) UPDATE {t} SET a = 0 WHERE (SELECT a FROM x) = 0", 0))
            reads.append(("SELECT * FROM {t} WHERE a = 0 FOR UPDATE", 5))
        }
        try await check(config(.mysql, server), reads: reads)
    }
}
