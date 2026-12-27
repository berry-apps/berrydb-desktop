import BerryDriverKit
import Testing

@testable import BerryCore

/// Where the checks of what a statement does find a call of a function.
@Suite("Function calls in SQL text")
struct SQLCallNotationTests {
    /// One function of each kind on the list.
    private static let listed = [
        "pg_terminate_backend", "pg_cancel_backend", "pg_sleep", "pg_advisory_lock", "pg_read_file", "pg_ls_dir",
        "lo_unlink", "dblink_exec", "query_to_xml", "nextval", "pg_drop_replication_slot", "drop_chunks",
        "run_command_on_workers", "http_get", "ts_stat",
    ]

    private static func effects(_ sql: String, driver: DriverID) -> [WriteEffect] {
        DangerGuard.classify(sql, driver: driver).map(\.effect)
    }

    private static func mayActOutside(_ sql: String, driver: DriverID) -> Bool {
        SQLReadProof.mayActOutside(SQLLexer.lex(sql, driver: driver), driver: driver)
    }

    private static func isProvenRead(_ sql: String, driver: DriverID) -> Bool {
        SQLReadProof.isPortablyReadOnly(sql, driver: driver)
            && SQLReadProof.isReadOnly([SQLLexer.lex(sql, driver: driver)], driver: driver)
    }

    // MARK: A function behind a value

    /// PostgreSQL calls the function in each of these forms (observed on
    /// PostgreSQL 18 with `pg_sleep`).
    @Test(arguments: listed)
    func aListedFunctionBehindAValueIsACall(function: String) {
        let statements = [
            "SELECT (a).\(function) FROM t",
            "SELECT (a).\"\(function)\" FROM t",
            "SELECT (a) . /* c */ \(function.uppercased()) FROM t",
            "SELECT (list)[1].\(function) FROM t",
            "SELECT (SELECT a FROM t).\(function)",
            "SELECT (t.a).b.\(function) FROM t",
            "SELECT id FROM t WHERE (a).\(function) IS NULL",
        ]
        for sql in statements {
            #expect(!Self.isProvenRead(sql, driver: .postgres), "\(sql)")
            #expect(!SQLReadProof.isPortablyReadOnly(sql, driver: nil), "\(sql)")
            #expect(Self.mayActOutside(sql, driver: .postgres), "\(sql)")
            #expect(!Self.effects(sql, driver: .postgres).contains(.read), "\(sql)")
            #expect(ReadOnlyMode.refusal(of: sql, driver: .postgres) == .change, "\(sql)")
        }
    }

    /// The proof takes no text with a `$`, whatever stands behind it.
    @Test(arguments: [
        "SELECT $1.pg_sleep", "SELECT $12.\"pg_sleep\"", "SELECT $1[1].pg_sleep", #"SELECT (a).U&"pg_\0073leep" FROM t"#,
        #"SELECT (a).U&"b".pg_sleep FROM t"#, "SELECT (a).b.c.d.e.f.g.h.i.j.pg_sleep FROM t",
    ])
    func aParameterAndAnEscapedNameAreSeenToo(sql: String) {
        #expect(!Self.isProvenRead(sql, driver: .postgres))
        #expect(Self.mayActOutside(sql, driver: .postgres))
        #expect(ReadOnlyMode.refusal(of: sql, driver: .postgres) != nil)
    }

    /// The row of a function that returns one value is that value, and its
    /// alias, or its own name without one, stands for the row.
    @Test(arguments: listed)
    func aListedFunctionBehindAFunctionInFromIsACall(function: String) {
        let statements = [
            "SELECT s.\(function) FROM abs(5) AS s",
            "SELECT s.\"\(function)\" FROM abs(5) AS s",
            "SELECT \"s\" . \(function.uppercased()) FROM abs(5) S",
            "SELECT lower.\(function) FROM lower('a')",
            "SELECT pg_catalog.lower.\(function) FROM pg_catalog.lower('a')",
            "SELECT s.\(function) FROM abs(5) AS s(value)",
            "SELECT s.\(function) FROM ROWS FROM (abs(5)) AS s",
            "SELECT s.\(function) FROM t, LATERAL abs(t.a) s",
            "SELECT id FROM t JOIN abs(5) AS s ON s.\(function) IS NULL",
            "SELECT current_user.\(function) FROM current_user",
            "WITH a AS (SELECT s.\(function) FROM abs(5) AS s) SELECT * FROM a",
        ]
        for sql in statements {
            #expect(!Self.isProvenRead(sql, driver: .postgres), "\(sql)")
            #expect(!SQLReadProof.isPortablyReadOnly(sql, driver: nil), "\(sql)")
            #expect(Self.mayActOutside(sql, driver: .postgres), "\(sql)")
            #expect(!Self.effects(sql, driver: .postgres).contains(.read), "\(sql)")
            #expect(ReadOnlyMode.refusal(of: sql, driver: .postgres) == .change, "\(sql)")
        }
    }

    /// Behind a table, a subquery or a WITH the name is a column, also when
    /// it begins like a listed function, and so is an ordinary column of a
    /// function.
    @Test(arguments: [
        "SELECT o.lo_date, o.sp_id FROM orders o WHERE o.id IN (1, 2) AND o.lo_date > 1",
        "SELECT count(l.lo_id), l.lo_date FROM lineorder l GROUP BY l.lo_date",
        "SELECT x.lo_date FROM (SELECT 1 AS lo_date) x", "SELECT x.lo_date FROM ONLY (orders) x",
        "SELECT x.lo_date FROM t JOIN (SELECT 1 AS lo_date) AS x ON (t.id = x.id)",
        "SELECT o.id FROM orders o JOIN items i USING (id) WHERE i.lo_total = 1",
        "SELECT v.lo_date FROM (VALUES (1)) AS v(lo_date)", "WITH o AS (SELECT 1 AS lo_date) SELECT o.lo_date FROM o",
        "WITH o(lo_date) AS (SELECT 1) SELECT o.lo_date FROM o",
        "SELECT g.sp_id, g.xp_total FROM report(1) AS g", "SELECT e.key, e.value FROM jsonb_each('{}') AS e",
    ])
    func columnsBehindTablesAndSubqueriesStayReads(sql: String) {
        #expect(!Self.mayActOutside(sql, driver: .postgres))
        #expect(Self.effects(sql, driver: .postgres) == [.read])
        #expect(ReadOnlyMode.refusal(of: sql, driver: .postgres) == nil)
    }

    private static func undeclared(_ sql: String, driver: DriverID = .postgres) -> [String] {
        let tokens = SQLLexer.lex(sql, driver: driver).statements[0].tokens
        func text(_ index: Int) -> String { tokens[index].text(in: sql) }
        return SQLCallNotation.undeclaredFields(tokens, driver: driver, text: text).map(text)
    }

    /// The row has no such column that the text shows, so the name can be a
    /// function. An unquoted name is folded to lower case, a quoted one not.
    @Test(arguments: [
        "SELECT s.own FROM abs(5) AS s", "SELECT s.own FROM abs(5) s", "SELECT lower.own FROM lower('a')",
        "SELECT s.own FROM t, abs(5) AS s", "SELECT s.own FROM t JOIN LATERAL abs(t.a) AS s ON true",
        "SELECT s.own FROM (abs(5) AS s CROSS JOIN t)", "SELECT s.own FROM ROWS FROM (abs(5)) AS s",
        "SELECT s.own FROM t JOIN u ON t.where = u.id, abs(5) AS s", "SELECT s.own FROM CAST(5 AS int) AS s",
        "SELECT s.own FROM current_date AS s", "SELECT s.own FROM abs(5) AS s(value)",
        "SELECT s.own FROM abs(5) AS s(own numeric((8)))", "SELECT s.own FROM abs(5) AS s(\"OWN\")", "SELECT s.own FROM abs(5) AS s(v own)",
        "SELECT s.own, (SELECT 1 FROM abs(6) AS s(own)) FROM abs(5) AS s",
        "SELECT \(String(repeating: "a", count: 63))b.own FROM abs(5) AS \(String(repeating: "a", count: 63))c",
    ])
    func aNameBehindAFunctionInFromIsNoDeclaredColumn(sql: String) {
        #expect(Self.undeclared(sql) == ["own"])
        #expect(Self.undeclared(sql, driver: .sqlite).isEmpty)
    }

    @Test(arguments: [
        "SELECT s.own FROM abs(5) AS s(own)", "SELECT S.OWN FROM abs(5) s(own)", "SELECT s.\"own\" FROM abs(5) AS s(OWN)",
        "SELECT r.b FROM coalesce(NULL::record) AS r(a numeric(8, 2), b int)", "SELECT s.* FROM abs(5) AS s",
        "SELECT o.id, count(*) AS n FROM orders o GROUP BY o.id ORDER BY o.id, lower(o.name)",
        "SELECT users.id, count(orders.id) AS orders FROM users JOIN orders ON orders.user_id = users.id GROUP BY users.id",
        "SELECT name, rows FROM (SELECT 1) AS x WHERE x.rows IN (1, 2)", "SELECT x.n FROM (SELECT count(*) AS n FROM t) AS x",
        "SELECT extract(year FROM o.made) AS o, o.id FROM orders AS o", "WITH o(id) AS (SELECT 1) SELECT o.id FROM o",
        "SELECT s.ordinality FROM lower('a') WITH ORDINALITY AS s",
    ])
    func declaredColumnsAndThoseOfTablesAreNoCalls(sql: String) {
        #expect(Self.undeclared(sql).isEmpty)
    }

    /// `U&"…"` can spell any name, with a sign of the statement's choice.
    @Test(arguments: [
        #"SELECT (5).U&"!0070g_sleep" UESCAPE '!'"#, #"SELECT U&"!0070g_sleep" UESCAPE '!'(5)"#,
        #"SELECT u&"\0070g_sleep"(5)"#, #"SELECT 1 AS U&"plain" FROM t"#, #"SELECT s.id FROM t AS U&"s""#,
    ])
    func anEscapedNameIsNotProvenARead(sql: String) {
        #expect(!Self.isProvenRead(sql, driver: .postgres))
        #expect(!SQLReadProof.isPortablyReadOnly(sql, driver: nil))
        #expect(Self.mayActOutside(sql, driver: .postgres))
        #expect(Self.effects(sql, driver: .postgres) == [.unknown])
        #expect(ReadOnlyMode.refusal(of: sql, driver: .postgres) != nil)
    }

    /// The prefix belongs to names only, and to PostgreSQL only.
    @Test func otherUsesOfTheSignStayReads() {
        #expect(Self.effects("SELECT u & 1, U&'\\0061' FROM t", driver: .postgres) == [.read])
        #expect(Self.effects("SELECT u & \"mask\" FROM t", driver: .sqlite) == [.read])
    }

    /// A field of a composite value, and a column whose name begins like a
    /// listed function.
    @Test(arguments: [
        "SELECT (address).city FROM customers", "SELECT (address).\"City\" FROM customers",
        "SELECT (c.address).geo.latitude FROM customers AS c", "SELECT (history)[1].city FROM customers",
        "SELECT (address).* FROM customers", "SELECT (name).upper FROM customers",
        "SELECT t.sp_id, t.lo_date, t.xp_total FROM t", "SELECT shop.t.sp_id FROM shop.t",
        "SELECT app.shop.t.sp_id FROM shop.t", "SELECT \"t\".\"sp_id\" FROM \"t\"", "SELECT count(*) AS sp_count FROM t",
        "SELECT sp_id FROM t WHERE (a) = 1 AND sp_id > 1.5",
    ])
    func fieldsAndColumnsStayReads(sql: String) {
        #expect(Self.isProvenRead(sql, driver: .postgres))
        #expect(!Self.mayActOutside(sql, driver: .postgres))
        #expect(Self.effects(sql, driver: .postgres) == [.read])
        #expect(ReadOnlyMode.refusal(of: sql, driver: .postgres) == nil)
    }

    /// Only PostgreSQL has the notation. Elsewhere the bracket ends a name.
    @Test(arguments: [DriverID.sqlserver, .sqlite, .libsql])
    func aColumnBehindABracketedNameStaysARead(driver: DriverID) {
        let sql = "SELECT [o].sp_id, [o].[lo_date] FROM [Orders] AS [o]"
        #expect(Self.isProvenRead(sql, driver: driver))
        #expect(Self.effects(sql, driver: driver) == [.read])
    }

    /// The body of a block is read like a statement outside one.
    @Test func aBlockFindsTheCallToo() {
        let sql = "DO $$ BEGIN PERFORM (5).pg_sleep; END $$"
        #expect(Self.effects(sql, driver: .postgres).contains(.serverSideEffect))
    }

    // MARK: Names in double quotes on MySQL

    @Test(arguments: [#"SELECT "sleep"(5)"#, #"SELECT "get_lock" /* c */ ('a', 5)"#, "SELECT `sleep` (5)"])
    func aNameInDoubleQuotesIsACallOnMySQL(sql: String) {
        #expect(!SQLReadProof.isPortablyReadOnly(sql, driver: .mysql))
        #expect(Self.mayActOutside(sql, driver: .mysql))
        #expect(Self.effects(sql, driver: .mysql) == [.serverSideEffect])
        #expect(ReadOnlyMode.refusal(of: sql, driver: .mysql) == .change)
    }

    @Test(arguments: [
        #"SELECT "sleep" FROM t"#, #"SELECT * FROM t WHERE a IN ("sleep", "get_lock")"#, #"SELECT concat("sleep", (1))"#,
    ])
    func aStringInDoubleQuotesStaysAString(sql: String) {
        #expect(Self.effects(sql, driver: .mysql) == [.read])
    }

    // MARK: SHOW

    @Test(arguments: [
        "SHOW TABLES WHERE sleep(5)", "SHOW VARIABLES WHERE get_lock('a', 5) = 1", "SHOW COLUMNS FROM t WHERE `sleep`(5)",
        "SHOW STATUS WHERE (SELECT get_lock('a', 5))", #"SHOW TABLES WHERE "sleep" (5)"#,
    ])
    func aShowThatCallsAListedFunctionIsNoRead(sql: String) {
        #expect(Self.effects(sql, driver: .mysql) == [.serverSideEffect])
        #expect(ReadOnlyMode.refusal(of: sql, driver: .mysql) == .change)
        #expect(!SQLReadProof.isPortablyReadOnly(sql, driver: .mysql))
    }

    // MARK: Common reads

    private static let commonReads = [
        "SELECT * FROM orders", "SELECT id, name FROM orders WHERE id = 1 ORDER BY name LIMIT 10",
        "SELECT o.id, c.name FROM orders o JOIN customers c ON c.id = o.customer_id",
        "SELECT o.id FROM orders o LEFT JOIN items i ON (i.order_id = o.id) WHERE (o.total) > 5",
        "SELECT count(*), sum(total), max(o.created_at) FROM orders o GROUP BY o.status HAVING count(*) > 1",
        "SELECT * FROM orders WHERE id IN (SELECT order_id FROM items) AND note LIKE '%sleep(%'",
        "SELECT CASE WHEN total > 5 THEN 'a' ELSE 'b' END AS size FROM orders",
        "SELECT coalesce(o.note, 'none') AS note FROM orders AS o",
        "WITH recent AS (SELECT * FROM orders) SELECT recent.id FROM recent",
        "SELECT (o.total + 1) * 2 AS a, o.total FROM orders o",
    ]

    private static let readsOfEngine: [DriverID: [String]] = [
        .postgres: [
            "SHOW search_path", "SHOW ALL", "SHOW TIME ZONE", "SHOW transaction_isolation", "SELECT now()::date",
            "SELECT data->>'a', data #>> '{a,b}' FROM t", "SELECT (data->'a')::int FROM t",
            "SELECT (regexp_match(a, 'b'))[1] FROM t", "SELECT (string_to_array(a, ','))[1:2] FROM t",
            "SELECT * FROM t WHERE id = ANY($1)", "SELECT $1::int", "SELECT DISTINCT ON (a) a, b FROM t",
            "SELECT row_number() OVER (PARTITION BY t.a ORDER BY t.b) FROM t", "SELECT (t).id FROM t",
            "SELECT (each(h)).key, (each(h)).value FROM t", "SELECT (jsonb_each(data)).* FROM t",
            "SELECT (date_trunc('day', a)).b FROM t", "SELECT * FROM unnest(ARRAY[1, 2]) WITH ORDINALITY AS u(a, n)",
            "TABLE t", "VALUES (1, 'a')", "EXPLAIN SELECT * FROM t",
        ],
        .mysql: [
            "SHOW TABLES", "SHOW FULL TABLES", "SHOW DATABASES LIKE 'a%'", "SHOW CREATE TABLE orders",
            "SHOW CREATE VIEW v", "SHOW CREATE PROCEDURE sleep", "SHOW COLUMNS FROM orders", "SHOW FULL COLUMNS FROM orders",
            "SHOW INDEX FROM orders", "SHOW KEYS FROM orders", "SHOW TABLE STATUS WHERE Name = 'orders'",
            "SHOW TABLE STATUS WHERE Name IN ('orders', 'items')", "SHOW VARIABLES LIKE 'max_%'",
            "SHOW GLOBAL STATUS WHERE Variable_name = 'Uptime'", "SHOW VARIABLES WHERE lower(Variable_name) LIKE 'a%'",
            "SHOW PROCESSLIST", "SHOW FULL PROCESSLIST", "SHOW GRANTS", "SHOW GRANTS FOR 'ann'@'%'",
            "SHOW GRANTS FOR CURRENT_USER()", "SHOW WARNINGS", "SHOW ERRORS LIMIT 5", "SHOW COUNT(*) WARNINGS",
            "SHOW ENGINES", "SHOW ENGINE INNODB STATUS", "SHOW TRIGGERS LIKE 'orders'", "SHOW EVENTS",
            "SHOW FUNCTION STATUS WHERE Db = 'shop'", "SHOW PROCEDURE STATUS", "SHOW COLLATION", "SHOW CHARACTER SET",
            "SHOW BINARY LOGS", "SHOW MASTER STATUS", "SHOW REPLICA STATUS", "SHOW PLUGINS", "SHOW OPEN TABLES",
            "SHOW PROFILE FOR QUERY 1", "SHOW EXPLAIN FOR 5", "DESCRIBE orders", "EXPLAIN SELECT * FROM orders",
            #"SELECT "a" "b""#, "SELECT `o`.`id` FROM `orders` `o`", "SELECT * FROM orders WHERE id = ?",
        ],
        .sqlite: [
            "PRAGMA table_info(orders)", "SELECT [o].[id] FROM [orders] [o]", "SELECT * FROM pragma_table_info('orders')",
            "SELECT json_extract(data, '$.a') FROM orders", "EXPLAIN QUERY PLAN SELECT * FROM orders",
        ],
        .sqlserver: [
            "SELECT TOP (10) [o].[id] FROM [dbo].[orders] AS [o]", "SELECT [shop].dbo.orders.id FROM [shop].dbo.orders",
            "SELECT id FROM orders ORDER BY id OFFSET 0 ROWS FETCH NEXT 5 ROWS ONLY",
        ],
    ]

    @Test(arguments: [DriverID.postgres, .mysql, .sqlite, .sqlserver])
    func commonReadsStayReads(driver: DriverID) {
        for sql in Self.commonReads + (Self.readsOfEngine[driver] ?? []) {
            #expect(Self.effects(sql, driver: driver) == [.read], "\(sql)")
            #expect(ReadOnlyMode.refusal(of: sql, driver: driver) == nil, "\(sql)")
        }
        for sql in Self.commonReads {
            #expect(SQLReadProof.isPortablyReadOnly(sql, driver: driver), "\(sql)")
        }
    }

    // MARK: Cost

    /// A long row of names, and a value behind many digits, are looked back
    /// over once for each name.
    @Test func longChainsStayLinear() {
        let chain = "SELECT (a)" + String(repeating: ".b", count: 5_000) + ", $" + String(repeating: "1", count: 5_000) + ".c"
        #expect(DangerGuard.classificationSteps(chain, driver: .postgres) <= 12 * chain.unicodeScalars.count)
        let calls = "SELECT s.pg_sleep FROM " + Array(repeating: "abs(5) AS s", count: 5_000).joined(separator: ", ")
        #expect(DangerGuard.classificationSteps(calls, driver: .postgres) <= 12 * calls.unicodeScalars.count)
        let tokens = SQLLexer.lex(chain, driver: .postgres).statements[0].tokens
        let last = tokens.count - 1
        #expect(SQLCallNotation.followsValue(tokens, at: last, driver: .postgres))
        #expect(!SQLCallNotation.followsValue(tokens, at: last, driver: .mysql))
    }

    private final class Reads { var count = 0 }

    private struct CountedToken: SQLCallToken {
        let token: SQLToken
        let reads: Reads
        var kind: SQLToken.Kind {
            reads.count += 1
            return token.kind
        }
    }

    /// Each list of columns begins inside the one before it and none ends.
    @Test func listsOfColumnsInsideEachOtherStayLinear() {
        let sql = "SELECT x " + String(repeating: "FROM f()s(x ", count: 1_000)
        let reads = Reads()
        let tokens = SQLLexer.lex(sql, driver: .postgres).statements[0].tokens.map { CountedToken(token: $0, reads: reads) }

        let fields = SQLCallNotation.undeclaredFields(tokens, driver: .postgres) { tokens[$0].token.text(in: sql) }

        #expect(fields.isEmpty)
        #expect(tokens.count >= 7_000)
        #expect(reads.count <= 60 * tokens.count)
    }
}
