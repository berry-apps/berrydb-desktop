import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// The part that needs no server.
@Suite("MySQL whole foreign keys from catalog rows")
struct MySQLForeignKeysTests {
    private func column(
        _ table: String, _ key: String, _ column: String, to parent: String, _ referenced: String?, nameCase: Int64 = 0
    ) -> [BerryValue] {
        [
            .text("shop"), .text(table), .text(key), .text(column), .text("shop"), .text(parent),
            referenced.map { .text($0) } ?? .null, .int(nameCase),
        ]
    }

    private func table(_ name: String) -> TableRef { TableRef(database: "shop", name: name) }

    /// MariaDB sorts `P` and `p` as equal, so the rows of their keys come
    /// mixed.
    @Test func rowsOfTwoKeysMayComeMixed() {
        var keys = MySQLForeignKeys(columns: [
            column("P", "k", "a", to: "x", "a"), column("p", "k", "c", to: "x", "a"),
            column("P", "k", "b", to: "x", "b"), column("p", "k", "d", to: "x", "b"),
        ])
        keys.addActions([
            [.text("shop"), .text("p"), .text("k"), .text("CASCADE"), .text("SET NULL")],
            [.text("other"), .text("P"), .text("k"), .text("CASCADE"), .text("CASCADE")],
        ])
        let read = keys.constraints
        #expect(read.map(\.source) == [table("P"), table("p")])
        #expect(read.map { $0.pairs.map(\.column) } == [["a", "b"], ["c", "d"]])
        #expect(read.map(\.onDelete) == [nil, .cascade])
        #expect(read.map(\.onUpdate) == [nil, .setNull])
        #expect(read.allSatisfy { $0.isEnforced == true && $0.isValidated == nil && $0.ordinal == 0 })
    }

    @Test func onlyTablesThatWereAskedForAreKept() {
        let rows = [column("a", "k", "x", to: "P", "id"), column("b", "k", "x", to: "p", "id")]
        var exact = MySQLForeignKeys(columns: rows)
        exact.keep(touching: [table("p")])
        #expect(exact.constraints.map(\.source.name) == ["b"])

        var folded = MySQLForeignKeys(columns: rows.map { $0.dropLast() + [.int(2)] })
        folded.keep(touching: [table("p")])
        #expect(folded.constraints.count == 2)
    }

    /// `P` refers to `p` and was not asked for.
    @Test func theKeyOfALookAlikeIsNotOneFromTheTable() {
        var keys = MySQLForeignKeys(columns: [column("P", "up", "x", to: "p", "id"), column("p", "out", "x", to: "q", "id")])
        keys.keep(from: [table("p")])
        #expect(keys.constraints.map(\.name) == ["out"])
        #expect(keys.sources == [table("p")])
    }

    /// A list of two names that look alike needs a third, see
    /// `MySQLIntrospector.condition`.
    @Test func tablesAreComparedByDatabaseAndName() {
        #expect(MySQLIntrospector.condition([table("p")], "S", "N") == "(S = 'shop' AND N = 'p')")
        #expect(MySQLIntrospector.condition([table("p"), table("P")], "S", "N") == "(S = 'shop' AND N IN ('P', 'p', ''))")
        #expect(MySQLIntrospector.condition([table("p"), TableRef(database: "a", name: "it's")], "S", "N")
            == "((S = 'a' AND N = 'it''s') OR (S = 'shop' AND N = 'p'))")
    }

    /// With `lower_case_table_names` 2 the table is listed as `Shop.Customers`
    /// and a key may hold either name in lower case.
    @Test func aParentStoredInLowerCaseIsLookedFor() {
        let listed = TableRef(database: "Shop", name: "Customers")
        #expect(MySQLIntrospector.condition([listed], "S", "N", alsoInLowerCase: true)
            == "(S IN ('Shop', 'shop', '') AND N IN ('Customers', 'customers', ''))")
        #expect(MySQLIntrospector.condition([table("p")], "S", "N", alsoInLowerCase: true) == "(S = 'shop' AND N = 'p')")

        var keys = MySQLForeignKeys(columns: [column("Orders", "k", "x", to: "customers", "id", nameCase: 2)])
        keys.keep(touching: [listed])
        keys.respellParents(as: [[.text("Shop"), .text("Orders")], [.text("Shop"), .text("Customers")]])
        #expect(keys.constraints.map(\.target) == [listed])
    }

    @Test func aParentStoredInLowerCaseGetsTheNameItIsListedWith() {
        let listing: [[BerryValue]] = [[.text("shop"), .text("Customers")]]
        var keys = MySQLForeignKeys(columns: [
            column("Orders", "k", "x", to: "customers", "id", nameCase: 2), column("Orders", "l", "y", to: "gone", nil, nameCase: 2),
        ])
        #expect(keys.mayMisspellParents)
        keys.respellParents(as: listing)
        #expect(keys.constraints.map(\.target) == [table("Customers"), table("gone")])
        #expect(!MySQLForeignKeys(columns: [column("a", "k", "x", to: "customers", "id")]).mayMisspellParents)
    }

    /// `a` of the first table is in an index and not among its columns.
    @Test func aKeyBesideAHiddenColumnIsNotWhole() {
        var hidden = MySQLHiddenColumns()
        for (name, columns) in [("cut", ["b", "c"]), ("whole", ["a", "b"])] {
            for column in columns { hidden.list(column, of: table(name).spelledOut) }
            hidden.addIndex(["b", "a"], of: table(name).spelledOut)
            hidden.addIndex(["c"], of: table(name).spelledOut)
        }
        #expect(hidden.tables == [table("cut").spelledOut, table("whole").spelledOut])
        hidden.list("c", of: table("whole").spelledOut)
        #expect(hidden.tables == [table("cut").spelledOut])

        var keys = MySQLForeignKeys(columns: [
            column("cut", "k", "b", to: "p", "y"), column("cut", "l", "c", to: "p", "z"), column("whole", "k", "b", to: "p", "y"),
        ])
        #expect(keys.constraints.allSatisfy { $0.isWhole })
        keys.markCut(by: hidden)
        #expect(keys.constraints.map(\.isWhole) == [false, true, true])
    }
}

/// Runs on every MySQL and MariaDB server that is set, each test in
/// databases of its own; skipped when none is.
@Suite("Whole foreign keys on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLForeignKeyConstraintTests {
    private static let shop = "bd_keys", sales = "bd_keys_sales", account = "bd_keys_reader"

    private func connect(
        _ server: TestServer, as user: String? = nil, password: String? = nil, database: String = shop
    ) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "keys", host: server.host, port: server.port,
            username: user ?? server.username, password: password ?? server.password, database: database
        ))
    }

    /// Creates `schema` in two empty databases and drops them afterwards,
    /// also when `body` throws.
    private func withSchema(
        _ server: TestServer, _ schema: [String], _ body: (MySQLDriverConnection) async throws -> Void
    ) async throws {
        let connection = try await connect(server, database: server.database ?? "berrydb_test")
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in connection.execute(sql) {} }
        }
        // The child first: the parent's database cannot go while a key
        // refers to it.
        let drops = [Self.sales, Self.shop].map { "DROP DATABASE IF EXISTS \($0)" } + ["DROP USER IF EXISTS \(Self.account)"]
        do {
            try await exec(drops + ["CREATE DATABASE \(Self.shop)", "CREATE DATABASE \(Self.sales)", "USE \(Self.shop)"])
            try await exec(schema)
            try await body(connection)
        } catch {
            try? await exec(drops)
            await connection.close()
            throw error
        }
        try await exec(drops)
        await connection.close()
    }

    private func isMariaDB(_ server: TestServer) -> Bool { server.label.contains("MARIADB") }

    private func table(_ name: String, in database: String = shop) -> TableRef { TableRef(database: database, name: name) }

    /// Without a rule of its own a key reads as NO ACTION on MySQL and as
    /// RESTRICT on MariaDB, which mean the same to InnoDB.
    private func key(
        _ server: TestServer, _ name: String, _ source: TableRef, _ target: TableRef, _ pairs: [(String, String?)],
        onDelete: ForeignKeyAction? = nil, onUpdate: ForeignKeyAction? = nil
    ) -> ForeignKeyConstraint {
        let unstated: ForeignKeyAction = isMariaDB(server) ? .restrict : .noAction
        return ForeignKeyConstraint(
            source: source, target: target, name: name, ordinal: 0,
            pairs: pairs.map { .init(column: $0.0, referencedColumn: $0.1) },
            onDelete: onDelete ?? unstated, onUpdate: onUpdate ?? unstated, isEnforced: true, isValidated: nil
        )
    }

    // MARK: - Keys

    @Test(arguments: TestServer.mysqlFamily)
    func eachReachReadsItsOwnKeys(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE customers (a INT, b INT, PRIMARY KEY (b, a))",
            """
            CREATE TABLE addresses (id INT PRIMARY KEY, x INT, y INT,
                CONSTRAINT owner FOREIGN KEY (y, x) REFERENCES customers (B, a) ON DELETE CASCADE ON UPDATE SET NULL)
            """,
            """
            CREATE TABLE \(Self.sales).orders (id INT PRIMARY KEY, shipping INT, billing INT,
                CONSTRAINT shipping FOREIGN KEY (shipping) REFERENCES \(Self.shop).addresses (id) ON DELETE SET NULL,
                CONSTRAINT billing FOREIGN KEY (billing) REFERENCES \(Self.shop).addresses (id))
            """,
            "CREATE TABLE tree (id INT PRIMARY KEY, up INT, CONSTRAINT up FOREIGN KEY (up) REFERENCES tree (id))",
        ]) { (connection) async throws -> Void in
            let introspector = connection.introspector
            let orders = table("orders", in: Self.sales)
            let owner = key(server, "owner", table("addresses"), table("customers"), [("y", "b"), ("x", "a")], onDelete: .cascade, onUpdate: .setNull)
            let shipping = key(server, "shipping", orders, table("addresses"), [("shipping", "id")], onDelete: .setNull)
            let billing = key(server, "billing", orders, table("addresses"), [("billing", "id")])
            let up = key(server, "up", table("tree"), table("tree"), [("up", "id")])

            #expect(try await introspector.foreignKeyConstraints(.touching([table("addresses")])) == [owner, billing, shipping])
            #expect(try await introspector.foreignKeyConstraints(.from([table("addresses"), orders])) == [owner, billing, shipping])
            #expect(try await introspector.foreignKeyConstraints(.from([TableRef(name: "addresses")])) == [owner])
            #expect(try await introspector.foreignKeyConstraints(.from([table("customers")])).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([table("tree"), table("customers")])) == [owner, up])
            #expect(try await introspector.foreignKeyConstraints(.inScope(.schemas([Self.shop]))) == [owner, up])
            #expect(try await introspector.foreignKeyConstraints(.inScope(.allUserSchemas)) == [owner, up])
            #expect(try await introspector.foreignKeyConstraints(.inScope(.schemas([]))).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([])).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([table("nowhere")])).isEmpty)
        }
    }

    /// `p` and `P` are two tables on these servers, whose
    /// `lower_case_table_names` is 0.
    @Test(arguments: TestServer.mysqlFamily)
    func namesWithCommasQuotesAndCapitalsAreReadWhole(server: TestServer) async throws {
        try await withSchema(server, [
            #"CREATE TABLE `Or,der "x" it's` (`Na,me` INT, `q"Q'` INT, PRIMARY KEY (`Na,me`, `q"Q'`))"#,
            #"""
            CREATE TABLE `Li,ne` (`a,b` INT, `c\d` INT,
                CONSTRAINT `f,k "1"` FOREIGN KEY (`a,b`, `c\d`) REFERENCES `Or,der "x" it's` (`Na,me`, `q"Q'`))
            """#,
            "CREATE TABLE p (id INT PRIMARY KEY)", "CREATE TABLE P (id INT PRIMARY KEY)",
            "CREATE TABLE small (x INT, CONSTRAINT s FOREIGN KEY (x) REFERENCES p (id))",
            "CREATE TABLE large (x INT, CONSTRAINT l FOREIGN KEY (x) REFERENCES P (id))",
        ]) { connection in
            let introspector = connection.introspector
            let parent = table(#"Or,der "x" it's"#)
            #expect(try await introspector.foreignKeyConstraints(.touching([parent])) == [
                key(server, #"f,k "1""#, table("Li,ne"), parent, [("a,b", "Na,me"), (#"c\d"#, #"q"Q'"#)]),
            ])
            let detail = try #require(try await introspector.tableDetails([parent]).first)
            #expect(detail.uniqueKeys == [UniqueKey(name: "PRIMARY", columns: ["Na,me", #"q"Q'"#])])
            #expect(try await introspector.foreignKeyConstraints(.touching([table("p")])).map(\.name) == ["s"])
            #expect(try await introspector.foreignKeyConstraints(.touching([table("P")])).map(\.name) == ["l"])
        }
    }

    /// `p` and `P`, `cafe` and `café` are pairs of tables that MariaDB takes
    /// for one when it compares and sorts names. Each keeps its own keys,
    /// columns and indexes, whichever are asked for together.
    @Test(arguments: TestServer.mysqlFamily)
    func tablesWhoseNamesLookAlikeAreNotMixed(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE x (id INT PRIMARY KEY)",
            "CREATE TABLE p (a INT, b INT, id INT UNIQUE, PRIMARY KEY (a, b), CONSTRAINT p_x FOREIGN KEY (a) REFERENCES x (id) ON DELETE CASCADE)",
            "CREATE TABLE P (b INT, c INT, PRIMARY KEY (b, c), CONSTRAINT p_up FOREIGN KEY (b) REFERENCES p (id) ON DELETE CASCADE)",
            "CREATE TABLE cafe (a INT, b INT, PRIMARY KEY (a, b), CONSTRAINT plain FOREIGN KEY (a) REFERENCES x (id))",
            "CREATE TABLE `caf\u{E9}` (b INT, c INT, PRIMARY KEY (b, c), CONSTRAINT accent FOREIGN KEY (b) REFERENCES x (id))",
        ]) { connection in
            let introspector = connection.introspector
            func names(_ reach: ForeignKeyReach) async throws -> Set<String?> {
                Set(try await introspector.foreignKeyConstraints(reach).map(\.name))
            }
            func primaryKeys(_ tables: [String]) async throws -> [[String]?] {
                try await introspector.tableDetails(tables.map { table($0) })
                    .map { $0.uniqueKeys?.first { $0.name == "PRIMARY" }?.columns }
            }
            let small = table("p"), large = table("P"), accent = "caf\u{E9}"
            #expect(try await names(.from([small])) == ["p_x"])
            #expect(try await names(.from([large])) == ["p_up"])
            #expect(try await names(.from([small, large])) == ["p_x", "p_up"])
            // `P` was not asked for, though its key refers to a table that was.
            #expect(try await names(.from([small, table("x")])) == ["p_x"])
            #expect(try await names(.touching([large])) == ["p_up"])
            #expect(try await names(.from([table("cafe"), table(accent)])) == ["plain", "accent"])
            let actions = try await introspector.foreignKeyConstraints(.from([small, large])).map(\.onDelete)
            #expect(actions == [.cascade, .cascade])

            #expect(try await primaryKeys(["p", "P"]) == [["a", "b"], ["b", "c"]])
            #expect(try await primaryKeys(["p", "x"]) == [["a", "b"], ["id"]])
            #expect(try await primaryKeys(["cafe", accent]) == [["a", "b"], ["b", "c"]])
            #expect(try await primaryKeys(["cafe", "x"]) == [["a", "b"], ["id"]])
            let detail = try #require(try await introspector.tableDetails([small, table("x")]).first)
            #expect(detail.columns.map(\.name) == ["a", "b", "id"])
            #expect(detail.indexes.first { $0.name == "PRIMARY" }?.columns == ["a", "b"])
        }
    }

    /// With the checks off a key may refer to a table that does not exist;
    /// its column is then the one the key was written with.
    @Test(arguments: TestServer.mysqlFamily)
    func aKeyToAMissingTableIsListed(server: TestServer) async throws {
        try await withSchema(server, [
            "SET foreign_key_checks = 0",
            "CREATE TABLE child (x INT, CONSTRAINT lost FOREIGN KEY (x) REFERENCES gone (Id))",
        ]) { (connection) async throws -> Void in
            #expect(try await connection.introspector.foreignKeyConstraints(.from([table("child")])) == [
                key(server, "lost", table("child"), table("gone"), [("x", "Id")]),
            ])
        }
    }

    /// Two tables of one database may each have a key of one name from
    /// MariaDB 12.1 on (https://mariadb.com/kb/en/foreign-keys/).
    @Test(arguments: TestServer.mysqlFamily)
    func twoKeysOfOneNameKeepTheirOwnActions(server: TestServer) async throws {
        guard server.label == "BERRYDB_TEST_MARIADB131" else { return }
        try await withSchema(server, [
            "CREATE TABLE parent (id INT PRIMARY KEY)",
            "CREATE TABLE a (x INT, CONSTRAINT k FOREIGN KEY (x) REFERENCES parent (id) ON DELETE CASCADE)",
            "CREATE TABLE b (y INT, CONSTRAINT k FOREIGN KEY (y) REFERENCES parent (id) ON DELETE SET NULL)",
        ]) { (connection) async throws -> Void in
            #expect(try await connection.introspector.foreignKeyConstraints(.touching([table("parent")])) == [
                key(server, "k", table("a"), table("parent"), [("x", "id")], onDelete: .cascade),
                key(server, "k", table("b"), table("parent"), [("y", "id")], onDelete: .setNull),
            ])
        }
    }

    // MARK: - Tables and unique keys

    /// An index is read backward as well, so all columns may be descending.
    /// A server that knows no descending index builds an ascending one, and
    /// `mixed` is in order there.
    @Test(arguments: TestServer.mysqlFamily)
    func aKeyTellsWhetherItsIndexHasTheRowsInOrder(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE t (a INT, b INT, UNIQUE KEY backward (a DESC, b DESC), UNIQUE KEY forward (a, b), UNIQUE KEY mixed (a, b DESC))",
            "CREATE TABLE m (a INT, UNIQUE KEY hashed (a) USING HASH, UNIQUE KEY tree (a) USING BTREE) ENGINE = MEMORY",
        ]) { connection in
            let descending = try await connection.queryAll(
                "SELECT COUNT(*) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = '\(Self.shop)' AND INDEX_NAME = 'mixed' AND COLLATION = 'D'"
            )
            let isMixed = descending.first?.first?.displayString == "1"
            let details = try await connection.introspector.tableDetails([table("t"), table("m")])
            #expect(details.map(\.uniqueKeys) == [
                [
                    UniqueKey(name: "backward", columns: ["a", "b"]), UniqueKey(name: "forward", columns: ["a", "b"]),
                    UniqueKey(name: "mixed", columns: ["a", "b"], isUnordered: isMixed),
                ],
                [UniqueKey(name: "hashed", columns: ["a"], isUnordered: true), UniqueKey(name: "tree", columns: ["a"])],
            ])
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func onlyIndexesOverWholeColumnsAreUniqueKeys(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE t (id INT PRIMARY KEY, a INT UNIQUE, b VARCHAR(50), c INT, d INT, UNIQUE KEY whole (c, a))",
            "CREATE UNIQUE INDEX prefix ON t (d, b(5))",
            "CREATE INDEX plain ON t (d)",
            "CREATE VIEW v AS SELECT id FROM t",
        ] + (isMariaDB(server) ? [] : ["CREATE UNIQUE INDEX expression ON t (d, (c + 1))"])) { connection in
            let introspector = connection.introspector
            let detail = try #require(try await introspector.tableDetails([table("t")]).first)
            #expect(detail.uniqueKeys == [
                UniqueKey(name: "a", columns: ["a"]), UniqueKey(name: "PRIMARY", columns: ["id"]),
                UniqueKey(name: "whole", columns: ["c", "a"]),
            ])
            #expect(try await introspector.tableRefs(in: .schemas([Self.shop])) == [table("t")])
        }
    }

    // MARK: - Privileges

    /// A privilege on the table a key belongs to shows the key, with the
    /// name of a parent the account cannot open. MariaDB leaves the actions
    /// out for an account that may only read. A privilege on the parent alone
    /// shows nothing, and neither server says that there is more.
    @Test(arguments: TestServer.mysqlFamily)
    func anAccountSeesTheKeysOfTheTablesItMayRead(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE parent (id INT PRIMARY KEY)",
            "CREATE TABLE child (x INT, CONSTRAINT k FOREIGN KEY (x) REFERENCES parent (id) ON DELETE CASCADE)",
            "CREATE USER \(Self.account) IDENTIFIED BY 'berrypass'",
            "GRANT SELECT ON \(Self.shop).child TO \(Self.account)",
        ]) { owner in
            func read(_ table: TableRef) async throws -> [ForeignKeyConstraint] {
                let reader = try await connect(server, as: Self.account, password: "berrypass")
                do {
                    let keys = try await reader.introspector.foreignKeyConstraints(.touching([table]))
                    await reader.close()
                    return keys
                } catch {
                    await reader.close()
                    throw error
                }
            }
            for asked in [table("child"), table("parent")] {
                let k = try #require(try await read(asked).first)
                #expect(k.source == table("child") && k.target == table("parent"))
                #expect(k.pairs == [.init(column: "x", referencedColumn: "id")])
                #expect(k.onDelete == (isMariaDB(server) ? nil : .cascade))
            }
            func exec(_ statements: [String]) async throws {
                for sql in statements { for try await _ in owner.execute(sql) {} }
            }
            // An account that may write sees the actions, from either end.
            try await exec(["GRANT INSERT ON \(Self.shop).child TO \(Self.account)"])
            for asked in [table("child"), table("parent")] {
                #expect(try await read(asked).map(\.onDelete) == [.cascade])
            }
            try await exec([
                "REVOKE SELECT, INSERT ON \(Self.shop).child FROM \(Self.account)",
                "GRANT SELECT ON \(Self.shop).parent TO \(Self.account)",
            ])
            #expect(try await read(table("parent")).isEmpty)
        }
    }

    /// The index of the key tells that it has another column.
    @Test(arguments: TestServer.mysqlFamily)
    func anAccountWithOneColumnGetsThatPartOfAKey(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE parent (a INT, b INT, PRIMARY KEY (a, b))",
            "CREATE TABLE child (x INT, y INT, CONSTRAINT k FOREIGN KEY (x, y) REFERENCES parent (a, b))",
            "CREATE USER \(Self.account) IDENTIFIED BY 'berrypass'",
            "GRANT SELECT (x) ON \(Self.shop).child TO \(Self.account)",
        ]) { _ in
            let reader = try await connect(server, as: Self.account, password: "berrypass")
            do {
                let keys = try await reader.introspector.foreignKeyConstraints(.touching([table("child")]))
                #expect(keys.map { $0.pairs.map(\.column) } == (isMariaDB(server) ? [] : [["x"]]))
                #expect(keys.allSatisfy { !$0.isWhole })
                let listed = try await reader.introspector.foreignKeys(scope: .schemas([Self.shop]))
                #expect(listed.isEmpty)
                let introspector = try #require(reader.introspector as? any TableRulesReading)
                let read = try await introspector.tableRules([table("child")])
                let rules = try #require(read[table("child")])
                #expect(rules.foreignKeys.isEmpty && rules.unknown?.contains("foreign_keys") == true)
            } catch {
                await reader.close()
                throw error
            }
            await reader.close()
        }
    }

    // MARK: - Views

    @Test(arguments: TestServer.mysqlFamily)
    func everyTableAndViewAViewReadsIsListed(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE orders (id INT PRIMARY KEY, total INT, placed DATE, doc TEXT)",
            "CREATE TABLE \(Self.sales).orders (id INT PRIMARY KEY)",
            "CREATE TABLE `odd``na.me` (id INT PRIMARY KEY)",
            """
            CREATE VIEW recent AS SELECT o.id, EXTRACT(YEAR FROM o.placed) AS y, 'from `x`.`y`' AS q
            FROM orders o, \(Self.sales).orders s WHERE s.id = o.id
            """,
            """
            CREATE VIEW top AS WITH t AS (SELECT * FROM recent), u (n) AS (SELECT COUNT(*) FROM `odd``na.me`)
            SELECT t.id FROM t JOIN u LEFT JOIN (SELECT id FROM orders UNION SELECT id FROM recent) d ON d.id = t.id
            WHERE EXISTS (SELECT 1 FROM \(Self.sales).orders x WHERE x.id = t.id) ORDER BY t.id, u.n LIMIT 3
            """,
            "CREATE VIEW nothing AS SELECT 1 AS one",
            "CREATE USER \(Self.account) IDENTIFIED BY 'berrypass'",
            "GRANT SELECT ON \(Self.shop).* TO \(Self.account)",
        ]) { connection in
            let introspector = connection.introspector
            let views = try await introspector.viewSources(scope: .schemas([Self.shop])).map { ($0.view, Set($0.sources)) }
            let found = Dictionary(uniqueKeysWithValues: views)
            let both: Set<TableRef> = [table("orders"), table("orders", in: Self.sales)]
            #expect(found == [
                table("recent"): both,
                table("top"): both.union([table("recent"), table("odd`na.me")]),
                table("nothing"): [],
            ])
            if !isMariaDB(server) {
                let usage = try await connection.queryAll("""
                    SELECT VIEW_NAME, TABLE_SCHEMA, TABLE_NAME FROM information_schema.VIEW_TABLE_USAGE
                    WHERE VIEW_SCHEMA = '\(Self.shop)'
                    """)
                #expect(Set(usage.map { $0.map(\.displayString) })
                    == Set(found.flatMap { view, sources in sources.map { [view.name, $0.database, $0.name] } }))
            }

            // `SELECT` alone does not show the text of a view.
            let reader = try await connect(server, as: Self.account, password: "berrypass")
            let hidden: Result<[ViewSources], any Error>
            do {
                hidden = .success(try await reader.introspector.viewSources(scope: .schemas([Self.shop])))
            } catch {
                hidden = .failure(error)
            }
            await #expect { _ = try await reader.queryAll("SELECT * FROM \(Self.sales).orders") } throws: {
                ($0 as? DriverError)?.isRefusal == true
            }
            await reader.close()
            #expect(try hidden.get().isEmpty)
        }
    }
}
