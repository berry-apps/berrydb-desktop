import BerryDriverKit
import BerryDriverTestKit
import Foundation
import MySQLNIO
import NIOCore
import Testing

@testable import BerryDriverMySQL

@Suite("Columns of a view as MySQL and MariaDB describe them")
struct MySQLViewColumnTests {
    private static func text(_ string: String) -> [UInt8] { [UInt8(string.utf8.count)] + Array(string.utf8) }

    private static func packet(table: String, orgTable: String, name: String, orgName: String) -> MySQLPacket {
        var definition: [UInt8] = text("def")
        for part in ["app", table, orgTable, name, orgName] { definition += text(part) }
        definition += [0x0C, 33, 0, 0xFF, 0, 0, 0, 0x03, 0, 0, 0, 0, 0]
        return MySQLPacket(payload: ByteBuffer(bytes: definition))
    }

    private static func definition(_ table: String, _ orgTable: String, _ orgName: String) throws -> MySQLProtocol.ColumnDefinition41 {
        var packet = packet(table: table, orgTable: orgTable, name: "c", orgName: orgName)
        return try .decode(from: &packet, capabilities: .clientDefault)
    }

    private static let orders = TableRef(database: "app", name: "orders")

    // MARK: The protocol

    /// Statement 7 is described and closed. The parameter that comes before
    /// its columns is none of them.
    @Test func noStatementIsExecuted() {
        let command = MySQLRowsCommand("select 1", binds: [], isRun: false)
        let answer: [[UInt8]] = [[0, 7, 0, 0, 0, 2, 0, 1, 0, 0, 0, 0]]
        var packets = answer.map { MySQLPacket(payload: ByteBuffer(bytes: $0)) }
        packets.append(Self.packet(table: "", orgTable: "", name: "?", orgName: ""))
        packets.append(Self.packet(table: "o", orgTable: "orders", name: "amount", orgName: "total"))
        packets.append(Self.packet(table: "", orgTable: "", name: "twice", orgName: ""))
        let replies = packets.map { command.reply(to: $0) }
        #expect(replies.map(\.isLast) == [false, false, false, true] && replies.filter { $0.error != nil }.isEmpty)
        let sent = replies.flatMap(\.packets).map { Array($0.payload.readableBytesView) }
        #expect(sent == [[0x19, 7, 0, 0, 0]])
        #expect(command.columns.map(\.name) == ["amount", "twice"] && command.rows.isEmpty)
    }

    @Test func aRefusedPrepareEndsTheCommand() {
        let command = MySQLRowsCommand("select 1", binds: [], isRun: false)
        let refusal: [UInt8] = [0xFF, 0x76, 0x04] + Array("#42000SELECT command denied".utf8)
        let end = command.reply(to: MySQLPacket(payload: ByteBuffer(bytes: refusal)))
        #expect(end.isLast && end.error != nil && end.packets.isEmpty)
    }

    /// What the server received, and that the connection works afterwards.
    @Test func theServerIsAskedToPrepareAndNotToRun() async throws {
        let stub = try await MySQLStatementStubServer()
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "view-columns", host: "127.0.0.1", port: stub.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable
        ))
        let sql = MySQLStatementStubServer.result(announcingColumns: 3), heard = Heard()
        var names: [String] = []
        var failure: (any Error)?
        do {
            let before = try await stub.observed().executed
            names = try await StatementText.$listener.withValue({ heard.add($0) }) { try await connection.describe(sql) }.map(\.name)
            try await stub.wait { $0.statementsClosed == 1 }
            let seen = try await stub.observed()
            #expect(seen.prepared == [sql] && seen.executed == before && seen.outOfOrder == 0)
        } catch {
            failure = error
        }
        try await stub.stop()
        await connection.close()
        if let failure { throw failure }
        #expect(names == ["c", "c", "c"] && heard.texts == [sql])
    }

    // MARK: Which answers are taken

    @Test func aRenamedColumnKeepsItsOrigin() throws {
        let tables = ["o": Self.orders]
        #expect(MySQLIntrospector.origin(try Self.definition("o", "orders", "total"), among: tables)
            == .column(ViewColumnStep(table: Self.orders, column: "total")))
        #expect(MySQLIntrospector.origin(try Self.definition("O", "orders", "total"), among: tables)
            == .column(ViewColumnStep(table: Self.orders, column: "total")))
    }

    /// The first answer is that of MySQL and the second that of MariaDB.
    @Test func aColumnOfAViewIsNamedWithTheView() throws {
        let view = TableRef(database: "app", name: "v1")
        for orgTable in ["v1", "o"] {
            #expect(MySQLIntrospector.origin(try Self.definition("o", orgTable, "amount"), among: ["o": view])
                == .column(ViewColumnStep(table: view, column: "amount")), "\(orgTable)")
        }
    }

    @Test func anExpressionAndAUnionHaveNoSingleColumn() throws {
        #expect(MySQLIntrospector.origin(try Self.definition("", "", ""), among: ["o": Self.orders]) == .noSingleColumn)
        #expect(MySQLIntrospector.origin(try Self.definition("", "", "id"), among: nil) == .noSingleColumn)
        #expect(MySQLIntrospector.origin(try Self.definition("u", "", "id"), among: nil) == .noSingleColumn)
    }

    /// `s` is a derived table. The first answer is that of MySQL and the
    /// second that of MariaDB.
    @Test func aColumnOfADerivedTableIsNotKnown() throws {
        let tables = ["o": Self.orders]
        for definition in [
            try Self.definition("s", "orders", "id"), try Self.definition("s", "s", "id"), try Self.definition("s", "", "n"),
            try Self.definition("", "orders", "id"), try Self.definition("o", "customers", "id"), try Self.definition("o", "orders", ""),
        ] {
            #expect(MySQLIntrospector.origin(definition, among: tables) == .notKnown(.columnsNotResolved), "\(definition.table) \(definition.orgTable)")
        }
        #expect(MySQLIntrospector.origin(try Self.definition("o", "orders", "id"), among: nil) == .notKnown(.columnsNotResolved))
    }

    @Test(arguments: [
        ("select `s`.`t`.`id` AS `id` from `s`.`t`", ["t": "s.t"]),
        ("select `o`.`id` AS `id` from ((`s`.`orders` `o` join `s`.`lines` `L` on((`o`.`id` = `L`.`order_id`))) left join `x`.`p` on((`x`.`p`.`id` = `L`.`p`))) where (`o`.`id` > 1)",
         ["o": "s.orders", "l": "s.lines", "p": "x.p"]),
        ("select 1 AS `1`", [:]),
        ("select `a`.`id` AS `id` from `s`.`a`, `s`.`b` order by `s`.`c`", ["a": "s.a", "b": "s.b"]),
        ("select `d`.`n` AS `n` from (`s`.`t` join (select `s`.`u`.`x` AS `n` from `s`.`u`) `d`)", ["t": "s.t"]),
        ("with `w` as (select `s`.`t`.`a` AS `a` from `s`.`t`) select `w`.`a` AS `a` from (`w` join `s`.`o`)", ["o": "s.o"]),
        // MariaDB leaves the names of WITH without quotes.
        ("with w as (select `s`.`t`.`a` AS `a` from `s`.`t`)select `w`.`a` AS `a` from `w` `q` join `s`.`o`", ["o": "s.o"]),
        // A derived table with the name that the partitioned one had.
        ("select `t`.`a` AS `a` from (`s`.`t` PARTITION (`p0`) `x` join (select `s`.`t`.`b` AS `a` from `s`.`t`) `t`)", [:]),
        ("select `j`.`x` AS `x` from (`s`.`t` join json_table(`s`.`t`.`doc`,'$[*]' columns (`x` int path '$.x')) `j`)", ["t": "s.t"]),
        ("select extract(year from `s`.`t`.`d`) AS `y`,(select max(`s`.`u`.`a`) from `s`.`u`) AS `m` from `s`.`t` use index (`a`,`b`)", ["t": "s.t"]),
        ("select `s`.`t`.`a` is distinct from `s`.`t`.`b` AS `d` from `s`.`t`", ["t": "s.t"]),
        ("select `s`.`A`.`x` AS `x` from `s`.`A` join `r`.`a`", [:]),
        ("select `s`.`t`.`id` AS `id` from (`s`.`t`", [:]), (#"select 1 from "s"."t""#, [:]), ("", [:]),
    ] as [(String, [String: String])])
    func onlyTablesOfTheOutermostQueryAreNamed(text: String, expected: [String: String]) {
        let tables = MySQLViewText.outermostTables(of: text)
        #expect(tables?.mapValues { "\($0.database ?? "").\($0.name)" } == expected)
    }

    @Test(arguments: [
        "select `s`.`a`.`id` AS `id` from `s`.`a` union select `s`.`b`.`id` AS `id` from `s`.`b`",
        "(select `s`.`a`.`id` AS `id` from `s`.`a` limit 1) union all (select `s`.`b`.`id` AS `id` from `s`.`b`)",
        "select `s`.`a`.`id` AS `id` from `s`.`a` except select `s`.`b`.`id` AS `id` from `s`.`b`",
    ])
    func aUnionHasNoTablesOfItsOwn(text: String) {
        #expect(MySQLViewText.outermostTables(of: text) == nil)
        #expect(MySQLViewText.outermostTables(of: "select `u`.`id` AS `id` from (\(text)) `u`") == [:])
    }

    // MARK: Statements

    @Test func onlyTheCatalogIsAskedForTexts() {
        #expect(MySQLIntrospector.viewTextSQL(TableRef(database: "app", name: "it's")) == """
            SELECT VIEW_DEFINITION, @@SESSION.sql_mode FROM information_schema.VIEWS
            WHERE (TABLE_SCHEMA = 'app' AND TABLE_NAME = 'it''s')
            """)
        #expect(MySQLIntrospector.columnsSQL(of: [TableRef(database: "app", name: "v1"), Self.orders]) == """
            SELECT TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME FROM information_schema.COLUMNS
            WHERE (TABLE_SCHEMA = 'app' AND TABLE_NAME IN ('orders', 'v1', ''))
            ORDER BY TABLE_SCHEMA, TABLE_NAME, ORDINAL_POSITION
            """)
    }

    @Test func aTextThatTheSessionReadsInAnotherWayIsNotSent() {
        let escaped = #"select 'a\'b' AS `x`"#
        #expect(MySQLIntrospector.readsAnother(escaped, in: "STRICT_TRANS_TABLES,NO_BACKSLASH_ESCAPES"))
        #expect(!MySQLIntrospector.readsAnother(escaped, in: "ANSI_QUOTES,STRICT_TRANS_TABLES"))
        #expect(!MySQLIntrospector.readsAnother("select 1 AS `x`", in: "NO_BACKSLASH_ESCAPES"))
        #expect(MySQLIntrospector.readsAnother("select '' AS `x`", in: "EMPTY_STRING_IS_NULL"))
    }
}

/// Runs on every MySQL and MariaDB server that is set; skipped when none is.
@Suite("Columns of a view on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLViewColumnsServerTests {
    private static let database = "bd_view_columns", viewer = "bd_view_columns_viewer", describer = "bd_view_columns_describer"

    private func connect(_ server: TestServer, as user: String? = nil) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "view-columns", host: server.host, port: server.port,
            username: user ?? server.username, password: user == nil ? server.password : "berrypass",
            database: user == nil ? server.database : Self.database
        ))
    }

    /// The releases whose answers are known in every case below. The others
    /// may leave a source unknown and never name a wrong one.
    private func isMeasured(_ server: TestServer) -> Bool { ["BERRYDB_TEST_MYSQL", "BERRYDB_TEST_MARIADB"].contains(server.label) }

    private func column(_ table: String, _ name: String) -> ViewColumns.Origin {
        .column(ViewColumnStep(table: TableRef(database: Self.database, name: table), column: name))
    }

    private func columns(of view: String, on connection: MySQLDriverConnection) async throws -> ViewColumns {
        let introspector = try #require(connection.introspector as? any ViewColumnReading)
        return try await introspector.columns(ofView: TableRef(database: Self.database, name: view))
    }

    private func withDatabase(
        _ server: TestServer, _ statements: [String], _ body: (MySQLDriverConnection) async throws -> Void
    ) async throws {
        let owner = try await connect(server)
        func exec(_ statements: [String]) async throws {
            for sql in statements { _ = try await owner.queryAll(sql) }
        }
        let drops = ["DROP DATABASE IF EXISTS \(Self.database)", "DROP USER IF EXISTS \(Self.viewer)", "DROP USER IF EXISTS \(Self.describer)"]
        do {
            try await exec(drops + [
                "CREATE DATABASE \(Self.database)", "USE \(Self.database)", "CREATE TABLE orders (id int, total int)",
                "CREATE TABLE customers (id int, name varchar(20))",
                "CREATE VIEW v1 AS SELECT id, total AS amount, total * 2 AS twice FROM orders",
            ] + statements)
            try await body(owner)
        } catch {
            try? await exec(drops)
            await owner.close()
            throw error
        }
        try await exec(drops)
        await owner.close()
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theServerNamesTheSourceOfAColumn(server: TestServer) async throws {
        try await withDatabase(server, [
            "CREATE VIEW v2 AS SELECT o.amount AS paid, c.name AS customer, 'it''s \\\\ a' AS said FROM v1 o JOIN customers c ON c.id = o.id",
            "CREATE VIEW united AS SELECT id FROM orders UNION SELECT id FROM customers",
        ]) { connection in
            let v1 = try await columns(of: "v1", on: connection)
            #expect(v1.gap == nil && v1.origin(of: "id") == column("orders", "id") && v1.origin(of: "amount") == column("orders", "total"))
            #expect(v1.origin(of: "twice") == .noSingleColumn)
            let v2 = try await columns(of: "v2", on: connection)
            #expect(v2.origin(of: "customer") == column("customers", "name") && v2.origin(of: "said") == .noSingleColumn)
            let united = try await columns(of: "united", on: connection).origin(of: "id")
            // The view between is named, and not the table behind it.
            let allowed: [ViewColumns.Origin] = isMeasured(server) ? [column("v1", "amount")] : [column("v1", "amount"), .notKnown(.columnsNotResolved)]
            #expect(allowed.contains(v2.origin(of: "paid")))
            #expect(united == .noSingleColumn || (!isMeasured(server) && united == .notKnown(.columnsNotResolved)))
        }
    }

    /// `id` of the derived table is `total` of the table, and the table has
    /// another column called `id`.
    @Test(arguments: TestServer.mysqlFamily)
    func aColumnOfADerivedTableIsNeverGivenToAnother(server: TestServer) async throws {
        try await withDatabase(server, [
            "CREATE VIEW derived AS SELECT s.id FROM (SELECT total AS id FROM orders) s",
            "CREATE VIEW grouped AS SELECT orders.id, count(*) AS n FROM (SELECT DISTINCT total AS id FROM orders) orders GROUP BY orders.id",
            "CREATE VIEW named AS WITH orders AS (SELECT total AS id FROM bd_view_columns.orders) SELECT id FROM orders",
        ]) { connection in
            for view in ["derived", "grouped", "named"] {
                let origin = try await columns(of: view, on: connection).origin(of: "id")
                #expect(origin != column("orders", "id"), "\(view)")
                #expect(origin == .notKnown(.columnsNotResolved) || !isMeasured(server), "\(view)")
            }
        }
    }

    /// One branch must not stand for all of them.
    @Test(arguments: TestServer.mysqlFamily)
    func aUnionInsideNamesNoTable(server: TestServer) async throws {
        try await withDatabase(server, [
            "CREATE VIEW derived AS SELECT s.id FROM (SELECT id FROM orders UNION SELECT id FROM customers) s",
            "CREATE VIEW named AS WITH w AS (SELECT id FROM orders UNION ALL SELECT id FROM customers) SELECT w.id FROM w",
            "CREATE VIEW united AS SELECT id FROM orders UNION SELECT id FROM customers", "CREATE VIEW behind AS SELECT id FROM united",
        ]) { connection in
            for view in ["derived", "named", "behind"] {
                let origin = try await columns(of: view, on: connection).origin(of: "id")
                #expect(origin != column("orders", "id") && origin != column("customers", "id"), "\(view)")
            }
        }
    }

    /// The server counts what it was sent, and `f` counts how often it was
    /// called.
    @Test(arguments: TestServer.mysqlFamily)
    func noStatementOfTheViewIsRun(server: TestServer) async throws {
        try await withDatabase(server, [
            "CREATE TABLE calls (n int)",
            "CREATE FUNCTION f() RETURNS int DETERMINISTIC MODIFIES SQL DATA BEGIN INSERT INTO calls VALUES (1); RETURN 1; END",
            "CREATE VIEW calling AS SELECT id, f() AS x FROM orders WHERE id = f()",
            "CREATE VIEW nested AS SELECT s.x, (SELECT f()) AS y FROM (SELECT f() AS x) s", "INSERT INTO orders VALUES (1, 2)",
        ]) { connection in
            for view in ["calling", "nested"] { #expect(try await columns(of: view, on: connection).gap == nil, "\(view)") }
            #expect(try await connection.queryAll("SELECT count(*) FROM calls").first?.integer(0) == 0)

            func counts() async throws -> [String: Int] {
                let rows = try await connection.queryAll("SHOW SESSION STATUS WHERE Variable_name IN ('Com_stmt_prepare', 'Com_stmt_execute')")
                return Dictionary(rows.map { ($0.text(0) ?? "", Int($0.text(1) ?? "") ?? -1) }, uniquingKeysWith: { first, _ in first })
            }
            let before = try await counts(), heard = Heard()
            _ = try await StatementText.$listener.withValue({ heard.add($0) }) { try await columns(of: "v1", on: connection) }
            let after = try await counts()
            #expect(before.count == 2 && after["Com_stmt_execute"] == before["Com_stmt_execute"])
            #expect(after["Com_stmt_prepare"] == before["Com_stmt_prepare"].map { $0 + 1 })
            let view = TableRef(database: Self.database, name: "v1"), orders = TableRef(database: Self.database, name: "orders")
            #expect(heard.texts.count == 3 && heard.texts.first == MySQLIntrospector.viewTextSQL(view))
            #expect(heard.texts.last == MySQLIntrospector.columnsSQL(of: [view, orders]))
        }
    }

    /// The server checks the rights of the account that asks, and not those
    /// of the definer.
    @Test(arguments: TestServer.mysqlFamily)
    func aMissingRightOnTheTableIsSaid(server: TestServer) async throws {
        try await withDatabase(server, [
            "CREATE USER \(Self.viewer) IDENTIFIED BY 'berrypass'", "CREATE USER \(Self.describer) IDENTIFIED BY 'berrypass'",
            "GRANT SELECT ON \(Self.database).v1 TO \(Self.viewer)", "GRANT SELECT, SHOW VIEW ON \(Self.database).v1 TO \(Self.describer)",
        ]) { _ in
            for (user, gap) in [(Self.viewer, RoutineGap.missingRight("SHOW VIEW")), (Self.describer, .missingRight(nil))] {
                let limited = try await connect(server, as: user)
                let found: ViewColumns
                do {
                    found = try await columns(of: "v1", on: limited)
                } catch {
                    await limited.close()
                    throw error
                }
                await limited.close()
                #expect(found == ViewColumns(gap: gap), "\(user)")
            }
        }
    }

    /// The server gave the text, and BerryDB does not send it.
    @Test(arguments: TestServer.mysqlFamily)
    func aTextThatTheSessionReadsInAnotherWayIsNotSupported(server: TestServer) async throws {
        try await withDatabase(server, [#"CREATE VIEW with_backslash AS SELECT id, 'a\\b' AS x FROM orders"#]) { connection in
            _ = try await connection.queryAll("SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES'")
            #expect(try await columns(of: "with_backslash", on: connection) == ViewColumns(gap: .notSupported))
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aViewWhoseTableIsGoneHasAReason(server: TestServer) async throws {
        try await withDatabase(server, ["DROP TABLE orders"]) { connection in
            let broken = try await columns(of: "v1", on: connection)
            guard case .failed? = broken.gap else { throw ConformanceFailure("\(String(describing: broken.gap))") }
            #expect(broken.sources.isEmpty)
            #expect(try await columns(of: "gone", on: connection) == ViewColumns(gap: .notGiven))
        }
    }
}
