import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

@Suite("Columns of a view in the tree of Postgres")
struct PostgresViewTreeTests {
    /// An entry in the form of version 16.
    private static func entry(
        _ place: Int, _ name: String, from table: Int = 0, _ column: Int = 0, isJunk: Bool = false,
        expression: String = "{VAR :varno 1 :varattno 2 :vartype 23 :location 15}"
    ) -> String {
        "{TARGETENTRY :expr \(expression) :resno \(place) :resname \(name) :ressortgroupref 0 :resorigtbl \(table) :resorigcol \(column) :resjunk \(isJunk)}"
    }

    private static func tree(_ entries: [String], before: String = ":rtable ({RANGETBLENTRY :alias <> :rtekind 0})") -> String {
        "({QUERY :commandType 1 :querySource 0 :utilityStmt <> \(before) :targetList (\(entries.joined(separator: " "))) :groupClause <> :stmt_len 0})"
    }

    private static func column(_ place: Int64, _ table: Int64? = nil, _ origin: Int64 = 0) -> PostgresViewTree.Column {
        .init(place: place, source: table.map { .init(table: $0, place: origin) })
    }

    @Test func aColumnHasTheNumbersOfItsSource() {
        let text = Self.tree([
            Self.entry(1, "id", from: 16_385, 1), Self.entry(2, "twice", expression: "{OPEXPR :opno 514 :args ({VAR :varno 1} {CONST :constvalue 4 [ 2 0 0 0 ]})}"),
            Self.entry(3, #"a\ :resno\ \(b\}"#, from: 16_390, 7),
        ])
        #expect(PostgresViewTree.columns(in: text) == [Self.column(1, 16_385, 1), Self.column(2), Self.column(3, 16_390, 7)])
    }

    /// `ORDER BY` on what is not shown adds an entry without a name.
    @Test func hiddenKeyColumnsAreLeftOut() {
        let text = Self.tree([Self.entry(1, "id", from: 5, 1), Self.entry(2, "<>", from: 5, 2, isJunk: true)])
        #expect(PostgresViewTree.columns(in: text) == [Self.column(1, 5, 1)])
    }

    /// The branches of a UNION and the tables in FROM have lists of their own.
    @Test func onlyTheOutermostQueryIsRead() {
        let inner = Self.tree([Self.entry(1, "id", from: 77, 1), Self.entry(2, "x", from: 77, 2)]).dropFirst().dropLast()
        let text = Self.tree([Self.entry(1, "id")], before: ":rtable ({RANGETBLENTRY :subquery \(inner) :inh true})")
        #expect(PostgresViewTree.columns(in: text) == [Self.column(1)])
        let sublink = "{SUBLINK :subselect \(inner)}"
        #expect(PostgresViewTree.columns(in: Self.tree([Self.entry(1, "n", expression: sublink)])) == [Self.column(1)])
    }

    /// Each expression adds a level, and a view can have thousands.
    @Test func aDeepExpressionIsRead() {
        let deep = String(repeating: "({X :a ", count: 200_000) + "<>" + String(repeating: "})", count: 200_000)
        #expect(PostgresViewTree.columns(in: Self.tree([Self.entry(1, "n", expression: "{Y :b \(deep)}")])) == [Self.column(1)])
    }

    @Test func aTreeThatIsNotUnderstoodSaysNothing() {
        let good = Self.tree([Self.entry(1, "id", from: 5, 1)])
        #expect(PostgresViewTree.columns(in: good) != nil)
        let changes: [(String, String)] = [
            (":resno 1", ":resno one"), (":resorigtbl 5", ""), (":resorigcol", ":origcol"), (":resjunk false", ""), (":resjunk false", ":resjunk 0"),
            ("TARGETENTRY", "TARGET"), ("QUERY", "PLANNEDSTMT"), (":targetList", ":outputList"), ("false}", "false)"), ("({QUERY", "{QUERY"),
            (":commandType 1", "commandType 1"),
        ]
        for (old, new) in changes {
            #expect(PostgresViewTree.columns(in: good.replacingOccurrences(of: old, with: new)) == nil, "\(old) as \(new)")
        }
        #expect(PostgresViewTree.columns(in: String(good.dropLast())) == nil && PostgresViewTree.columns(in: "") == nil)
        #expect(PostgresViewTree.columns(in: good + good) == nil && PostgresViewTree.columns(in: "<>") == nil)
        #expect(PostgresViewTree.columns(in: good.replacingOccurrences(of: "})", with: #"}\"#)) == nil)
    }

    @Test func onlyVersionsThatWereCheckedAreRead() {
        for version: Int64 in [120_022, 130_023, 140_025, 150_020, 160_016, 170_012, 180_007, 190_000] { #expect(PostgresViewTree.isKnown(version: version)) }
        for version: Int64 in [0, 90_624, 110_000, 200_000] { #expect(!PostgresViewTree.isKnown(version: version)) }
    }

    /// What the server did not give is told apart from what BerryDB cannot
    /// read.
    @Test func eachAnswerWithoutColumnsHasItsReason() {
        func gap(_ rows: [[BerryValue]]) -> RoutineGap? {
            if case .gap(let gap) = PostgresViewTree.answer(in: rows) { gap } else { nil }
        }
        func row(_ text: BerryValue, version: Int64 = 160_016, place: Int64 = 1, bytes: Int64 = 100) -> [BerryValue] {
            [.int(version), .int(place), .text("id"), .int(bytes), text]
        }
        let tree = BerryValue.text(Self.tree([Self.entry(1, "id", from: 5, 1)]))
        #expect(gap([row(tree)]) == nil)
        #expect(gap([]) == .notGiven && gap([row(.null)]) == .notGiven)
        #expect(gap([row(tree, version: 110_000)]) == .notSupported)
        #expect(gap([row(.text("({PLAN})"))]) == .notSupported && gap([row(tree, place: 2)]) == .notSupported)
        #expect(gap([row(.null, bytes: PostgresViewTree.mostBytes + 1)]) == .tooLong(bytes: Int(PostgresViewTree.mostBytes) + 1))
    }

    @Test func aLockIsToldApartFromOtherErrors() {
        func failed(_ code: String) -> DriverError {
            var fields = ServerErrorFields()
            fields.code = code
            return .queryFailed(message: "", code: nil, fields: fields)
        }
        #expect(ViewColumns.gap(for: failed("55P03"), driver: .postgres) == .locked)
        #expect(ViewColumns.gap(for: failed("42P01"), driver: .postgres) == .failed(code: "42P01"))
    }

    @Test func theCatalogIsAskedAndNotTheView() {
        #expect(PostgresViewTree.statement(for: TableRef(database: "app", name: "it's")) == """
            SELECT pg_catalog.current_setting('server_version_num')::bigint, a.attnum::bigint, a.attname::text,
                   CASE WHEN a.attnum = 1 THEN pg_catalog.octet_length(r.ev_action::text)::bigint END,
                   CASE WHEN a.attnum = 1 AND pg_catalog.octet_length(r.ev_action::text) <= 4194304 THEN r.ev_action::text END
            FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_catalog.pg_rewrite r ON r.ev_class = c.oid AND r.rulename = '_RETURN'
            JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
            WHERE n.nspname = 'app' AND c.relname = 'it''s'
              AND c.relkind IN ('v', 'm')
            ORDER BY a.attnum
            """)
        #expect(PostgresViewTree.statement(for: [.init(table: 9, place: 1), .init(table: 5, place: 2), .init(table: 5, place: 1)]) == """
            SELECT a.attrelid::bigint, a.attnum::bigint, n.nspname::text, c.relname::text, a.attname::text, c.relkind::text
            FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE (a.attrelid, a.attnum) IN ((5, 1), (5, 2), (9, 1))
            """)
    }
}

/// Runs on every PostgreSQL server that is set, in a schema of its own;
/// skipped when none is.
@Suite("Columns of a view on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresViewColumnsTests {
    private static let shop = "bd_view_columns", reader = "bd_view_columns_reader", wrapper = "bd_view_columns_wrapper"

    private func connect(_ server: TestServer, as user: String? = nil) async throws -> PostgresDriverConnection {
        try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "view-columns", host: server.host, port: server.port,
            username: user ?? server.username, password: user == nil ? server.password : "berrypass", database: server.database
        ))
    }

    private func table(_ name: String) -> TableRef { TableRef(database: Self.shop, name: name) }

    private func column(_ table: String, _ name: String) -> ViewColumns.Origin {
        .column(ViewColumnStep(table: self.table(table), column: name))
    }

    /// Creates `statements` in an empty schema, which is dropped again, also
    /// when `body` throws.
    private func withSchema(
        _ server: TestServer, _ statements: [String], _ body: (PostgresDriverConnection) async throws -> Void
    ) async throws {
        let connection = try await connect(server)
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in connection.execute(sql) {} }
        }
        let drops = [
            "DROP SCHEMA IF EXISTS \(Self.shop) CASCADE", "DROP ROLE IF EXISTS \(Self.reader)", "DROP FOREIGN DATA WRAPPER IF EXISTS \(Self.wrapper) CASCADE",
        ]
        do {
            try await exec(drops + [
                "CREATE SCHEMA \(Self.shop)", "SET search_path = \(Self.shop)", "CREATE TABLE orders (id int, total int, placed date)",
                "CREATE TABLE customers (id int, name text)",
            ] + statements)
            try await body(connection)
        } catch {
            try? await exec(drops)
            await connection.close()
            throw error
        }
        try await exec(drops)
        await connection.close()
    }

    private func columns(of view: String, on connection: PostgresDriverConnection) async throws -> ViewColumns {
        let introspector = try #require(connection.introspector as? any ViewColumnReading)
        return try await introspector.columns(ofView: table(view))
    }

    /// PostgreSQL leaves the first name in the tree.
    @Test(arguments: TestServer.postgresFamily)
    func aRenamedColumnKeepsItsOrigin(server: TestServer) async throws {
        try await withSchema(server, [
            #"CREATE VIEW v1 AS SELECT id, total AS amount, total * 2 AS twice, placed AS "a :resno b" FROM orders"#,
            "ALTER VIEW v1 RENAME COLUMN amount TO paid", "ALTER TABLE orders RENAME COLUMN total TO sum",
            "CREATE MATERIALIZED VIEW kept AS SELECT name AS title FROM customers",
        ]) { connection in
            let v1 = try await columns(of: "v1", on: connection)
            #expect(v1.gap == nil && v1.unknown.isEmpty && v1.sources.count == 4)
            #expect(v1.origin(of: "id") == column("orders", "id") && v1.origin(of: "paid") == column("orders", "sum"))
            #expect(v1.origin(of: "twice") == .noSingleColumn && v1.origin(of: "a :resno b") == column("orders", "placed"))
            #expect(try await columns(of: "kept", on: connection).origin(of: "title") == column("customers", "name"))
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func anExpressionAndAUnionHaveNoSingleColumn(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE VIEW v1 AS SELECT id, total AS amount FROM orders", "CREATE VIEW v2 AS SELECT amount AS sum FROM v1",
            "CREATE VIEW joined AS SELECT id FROM orders UNION SELECT id FROM customers",
            "CREATE VIEW grouped AS SELECT s.x, count(*) AS n FROM (SELECT total AS x FROM orders) s GROUP BY s.x",
            "CREATE VIEW sorted AS WITH w AS (SELECT id, name FROM customers) SELECT w.name FROM w ORDER BY w.id",
        ]) { connection in
            // The view between is named, and not the table behind it.
            #expect(try await columns(of: "v2", on: connection).origin(of: "sum") == column("v1", "amount"))
            #expect(try await columns(of: "joined", on: connection) == ViewColumns(placed: [("id", .noSingleColumn)]))
            let grouped = try await columns(of: "grouped", on: connection)
            #expect(grouped.origin(of: "x") == column("orders", "total") && grouped.origin(of: "n") == .noSingleColumn)
            #expect(try await columns(of: "sorted", on: connection) == ViewColumns(placed: [("name", column("customers", "name"))]))
        }
    }

    /// One branch must not stand for all of them.
    @Test(arguments: TestServer.postgresFamily)
    func aUnionInsideHasNoSingleColumn(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE VIEW derived AS SELECT s.id FROM (SELECT id FROM orders UNION SELECT id FROM customers) s",
            "CREATE VIEW named AS WITH w AS (SELECT id FROM orders UNION ALL SELECT id FROM customers) SELECT w.id FROM w",
            "CREATE VIEW joined AS SELECT id FROM orders UNION SELECT id FROM customers", "CREATE VIEW behind AS SELECT id FROM joined",
        ]) { connection in
            for view in ["derived", "named"] {
                let found = try await columns(of: view, on: connection)
                #expect(found == ViewColumns(placed: [("id", .noSingleColumn)]), "\(view)")
            }
            let behind = try await columns(of: "behind", on: connection)
            #expect(behind.origin(of: "id") == column("joined", "id"))
        }
    }

    /// Its data is never asked for, so the wrapper needs no library.
    @Test(arguments: TestServer.postgresFamily)
    func aForeignTableIsNamedAsOne(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE FOREIGN DATA WRAPPER \(Self.wrapper)", "CREATE SERVER \(Self.wrapper)_server FOREIGN DATA WRAPPER \(Self.wrapper)",
            "CREATE FOREIGN TABLE far (id int) SERVER \(Self.wrapper)_server", "CREATE VIEW v1 AS SELECT f.id, o.total FROM far f, orders o",
        ]) { connection in
            let v1 = try await columns(of: "v1", on: connection)
            #expect(v1.origin(of: "id") == column("far", "id") && v1.origin(of: "total") == column("orders", "total"))
            #expect(v1.foreignTables == [table("far")])
        }
    }

    /// The view fails when it is run, and nothing but the catalog is asked.
    @Test(arguments: TestServer.postgresFamily)
    func noStatementOfTheViewIsRun(server: TestServer) async throws {
        try await withSchema(server, ["CREATE VIEW broken AS SELECT id, 1 / (id - id) AS never FROM orders", "INSERT INTO orders VALUES (1)"]) { connection in
            let heard = Heard()
            let found = try await StatementText.$listener.withValue({ heard.add($0) }) { try await columns(of: "broken", on: connection) }
            #expect(found.origin(of: "id") == column("orders", "id") && found.origin(of: "never") == .noSingleColumn)
            let id = try #require(try await PostgresCatalogReader.oid(of: table("orders"), on: connection))
            #expect(heard.texts == [
                PostgresViewTree.statement(for: table("broken")), PostgresViewTree.statement(for: [.init(table: id, place: 1)]),
            ])
        }
    }

    /// An account that may read neither the view nor the table is told the
    /// same: the catalog hides nothing.
    @Test(arguments: TestServer.postgresFamily)
    func aMissingRightOnTheTableHidesNothing(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE VIEW v1 AS SELECT id FROM orders", "CREATE ROLE \(Self.reader) LOGIN PASSWORD 'berrypass'",
        ]) { _ in
            let limited = try await connect(server, as: Self.reader)
            let found: ViewColumns
            do {
                found = try await columns(of: "v1", on: limited)
            } catch {
                await limited.close()
                throw error
            }
            await limited.close()
            #expect(found.origin(of: "id") == column("orders", "id"))
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aViewThatIsGoneHasAReason(server: TestServer) async throws {
        try await withSchema(server, []) { connection in
            let gone = try await columns(of: "gone", on: connection), table = try await columns(of: "orders", on: connection)
            #expect(gone == ViewColumns(gap: .notGiven))
            #expect(table == ViewColumns(gap: .notGiven))
        }
    }
}
