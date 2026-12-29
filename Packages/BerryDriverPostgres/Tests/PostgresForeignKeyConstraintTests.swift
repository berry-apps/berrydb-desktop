import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

/// Runs on every PostgreSQL server that is set, each test in schemas of its
/// own; skipped when none is.
@Suite("Whole foreign keys on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresForeignKeyConstraintTests {
    private static let shop = "bd_keys", sales = "bd_keys_sales", role = "bd_keys_reader"

    private func connect(
        _ server: TestServer, as user: String? = nil, password: String? = nil
    ) async throws -> PostgresDriverConnection {
        try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "keys", host: server.host, port: server.port,
            username: user ?? server.username, password: password ?? server.password, database: server.database
        ))
    }

    /// Creates `schema` in two empty schemas and drops them afterwards, also
    /// when `body` throws.
    private func withSchema(
        _ server: TestServer, _ schema: [String],
        _ body: (PostgresDriverConnection) async throws -> Void
    ) async throws {
        let connection = try await connect(server)
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in connection.execute(sql) {} }
        }
        let drops = [Self.shop, Self.sales].map { "DROP SCHEMA IF EXISTS \($0) CASCADE" }
        do {
            try await exec(drops + ["CREATE SCHEMA \(Self.shop)", "CREATE SCHEMA \(Self.sales)", "SET search_path = \(Self.shop)"])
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

    private func majorVersion(_ connection: PostgresDriverConnection) async throws -> Int {
        let rows = try await connection.queryAll("SELECT current_setting('server_version_num')::int / 10000")
        guard case .int(let version) = rows[0][0] else { throw DriverError.notConnected }
        return Int(version)
    }

    private func table(_ name: String, in schema: String = shop) -> TableRef { TableRef(database: schema, name: name) }

    private func key(
        _ name: String, _ source: TableRef, _ target: TableRef, _ pairs: [(String, String)],
        onDelete: ForeignKeyAction = .noAction, onUpdate: ForeignKeyAction = .noAction
    ) -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: source, target: target, name: name, ordinal: 0,
            pairs: pairs.map { .init(column: $0.0, referencedColumn: $0.1) },
            onDelete: onDelete, onUpdate: onUpdate, isEnforced: true, isValidated: true
        )
    }

    // MARK: - Keys

    @Test(arguments: TestServer.postgresFamily)
    func eachReachReadsItsOwnKeys(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE customers (a int, b int, PRIMARY KEY (b, a))",
            """
            CREATE TABLE addresses (id int PRIMARY KEY, x int, y int,
                CONSTRAINT owner FOREIGN KEY (y, x) REFERENCES customers (b, a) ON DELETE CASCADE ON UPDATE SET NULL)
            """,
            """
            CREATE TABLE \(Self.sales).orders (id int PRIMARY KEY,
                shipping int CONSTRAINT shipping REFERENCES addresses ON DELETE RESTRICT,
                billing int CONSTRAINT billing REFERENCES addresses ON DELETE SET DEFAULT)
            """,
            "CREATE TABLE tree (id int PRIMARY KEY, up int CONSTRAINT up REFERENCES tree)",
        ]) { (connection) async throws -> Void in
            let introspector = connection.introspector
            let orders = table("orders", in: Self.sales)
            let owner = key("owner", table("addresses"), table("customers"), [("y", "b"), ("x", "a")], onDelete: .cascade, onUpdate: .setNull)
            let shipping = key("shipping", orders, table("addresses"), [("shipping", "id")], onDelete: .restrict)
            let billing = key("billing", orders, table("addresses"), [("billing", "id")], onDelete: .setDefault)
            let up = key("up", table("tree"), table("tree"), [("up", "id")])

            #expect(try await introspector.foreignKeyConstraints(.touching([table("addresses")])) == [owner, billing, shipping])
            #expect(try await introspector.foreignKeyConstraints(.from([table("addresses"), orders])) == [owner, billing, shipping])
            #expect(try await introspector.foreignKeyConstraints(.from([table("customers")])).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([table("tree")])) == [up])
            #expect(try await introspector.foreignKeyConstraints(.inScope(.schemas([Self.shop]))) == [owner, up])
            #expect(Set(try await introspector.foreignKeyConstraints(.inScope(.allUserSchemas))).isSuperset(of: [owner, shipping, billing, up]))
            #expect(try await introspector.foreignKeyConstraints(.inScope(.schemas([]))).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([])).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([table("nowhere")])).isEmpty)
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aKeySaysWhatItsServerDoesNotCheck(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE parent (id int PRIMARY KEY, v int, UNIQUE (id, v))",
            "CREATE TABLE child (a int, b int)",
            "ALTER TABLE child ADD CONSTRAINT part FOREIGN KEY (a, b) REFERENCES parent (id, v) ON DELETE SET NULL (b)",
            "ALTER TABLE child ADD CONSTRAINT late FOREIGN KEY (a) REFERENCES parent NOT VALID",
        ]) { connection in
            func keys() async throws -> [String?: ForeignKeyConstraint] {
                let all = try await connection.introspector.foreignKeyConstraints(.touching([table("parent")]))
                return Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
            }
            let part = try #require(try await keys()["part"]), late = try #require(try await keys()["late"])
            #expect(part.onDelete == .setNull)
            #expect(part.onDeleteColumns == ["b"])
            #expect(part.isValidated == true)
            #expect(late.onDeleteColumns == nil)
            #expect(late.isValidated == false)
            #expect(late.isEnforced == true)

            guard try await majorVersion(connection) >= 18 else { return }
            for sql in [
                "ALTER TABLE child ADD CONSTRAINT loose FOREIGN KEY (a) REFERENCES parent NOT ENFORCED",
                "CREATE TABLE rooms (id int4range, during daterange, PRIMARY KEY (id, during WITHOUT OVERLAPS))",
                """
                CREATE TABLE stays (room int4range, during daterange,
                    CONSTRAINT stay FOREIGN KEY (room, PERIOD during) REFERENCES rooms (id, PERIOD during))
                """,
            ] {
                for try await _ in connection.execute(sql) {}
            }
            let loose = try #require(try await keys()["loose"])
            #expect(loose.isEnforced == false)
            #expect(loose.isValidated == false)
            #expect(loose.matchesPeriod == false)
            let stay = try #require(try await connection.introspector.foreignKeyConstraints(.touching([table("rooms")])).first)
            #expect(stay.matchesPeriod)
            #expect(stay.pairs.map(\.column) == ["room", "during"])
            let rooms = try await connection.introspector.tableDetails([table("rooms")])
            #expect(rooms.first?.uniqueKeys == [UniqueKey(name: "rooms_pkey", columns: ["id", "during"], isUnordered: true)])
        }
    }

    /// The catalog still calls such a key valid, though a row without a
    /// parent goes in.
    @Test(arguments: TestServer.postgresFamily)
    func aKeyWhoseTriggersAreOffIsNotEnforced(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE p (id int PRIMARY KEY)", "CREATE TABLE q (id int PRIMARY KEY)", "CREATE TABLE r (id int PRIMARY KEY)",
            "CREATE TABLE child (a int CONSTRAINT a REFERENCES p)",
            "CREATE TABLE parent_off (b int CONSTRAINT b REFERENCES q)",
            "CREATE TABLE late (c int)",
            "ALTER TABLE late ADD CONSTRAINT c FOREIGN KEY (c) REFERENCES r NOT VALID",
            "ALTER TABLE child DISABLE TRIGGER ALL", "ALTER TABLE q DISABLE TRIGGER ALL", "ALTER TABLE late DISABLE TRIGGER ALL",
            "INSERT INTO child VALUES (999)",
        ]) { connection in
            let introspector = connection.introspector
            let off = try await introspector.foreignKeyConstraints(.inScope(.schemas([Self.shop])))
            #expect(off.map(\.name) == ["a", "c", "b"])
            #expect(off.map(\.isEnforced) == [false, false, false])
            #expect(off.map(\.isValidated) == [nil, false, nil])

            for try await _ in connection.execute("ALTER TABLE q ENABLE TRIGGER ALL") {}
            let on = try #require(try await introspector.foreignKeyConstraints(.touching([table("q")])).first)
            #expect(on.isEnforced == true)

            // One of the triggers that check the key, by its name.
            let triggers = try await connection.queryAll("SELECT tgname FROM pg_trigger WHERE tgrelid = 'q'::regclass AND tgisinternal")
            let name = try #require(triggers.first?.text(0))
            #expect(name.hasPrefix("RI_ConstraintTrigger"))
            for try await _ in connection.execute("ALTER TABLE q DISABLE TRIGGER \"\(name)\"") {}
            let without = try #require(try await introspector.foreignKeyConstraints(.touching([table("q")])).first)
            #expect(without.isEnforced == false)
        }
    }

    /// Both ends are partitioned, on two levels. Each table gets one key,
    /// however many copies PostgreSQL made of it.
    @Test(arguments: TestServer.postgresFamily)
    func aPartitionHasTheKeyOfItsTable(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE parent (id int PRIMARY KEY) PARTITION BY RANGE (id)",
            "CREATE TABLE parent_low PARTITION OF parent FOR VALUES FROM (0) TO (10) PARTITION BY RANGE (id)",
            "CREATE TABLE parent_lowest PARTITION OF parent_low FOR VALUES FROM (0) TO (5)",
            "CREATE TABLE child (id int, parent_id int CONSTRAINT whole REFERENCES parent) PARTITION BY RANGE (id)",
            "CREATE TABLE child_low PARTITION OF child FOR VALUES FROM (0) TO (10) PARTITION BY RANGE (id)",
            "CREATE TABLE child_lowest PARTITION OF child_low FOR VALUES FROM (0) TO (5)",
        ]) { connection in
            let introspector = connection.introspector
            let pair = [("parent_id", "id")]
            let whole = key("whole", table("child"), table("parent"), pair)
            #expect(try await introspector.foreignKeyConstraints(.touching([table("child")])) == [whole])
            #expect(try await introspector.foreignKeyConstraints(.touching([table("parent")])) == [whole])
            #expect(try await introspector.foreignKeyConstraints(.from([table("child")])) == [whole])
            #expect(try await introspector.foreignKeyConstraints(.inScope(.schemas([Self.shop]))) == [whole])

            for partition in ["child_low", "child_lowest"] {
                let own = key("whole", table(partition), table("parent"), pair)
                #expect(try await introspector.foreignKeyConstraints(.touching([table(partition)])) == [own])
                #expect(try await introspector.foreignKeyConstraints(.from([table(partition)])) == [own])
            }
            for partition in ["parent_low", "parent_lowest"] {
                let inbound = try await introspector.foreignKeyConstraints(.touching([table(partition)]))
                #expect(inbound.map(\.source) == [table("child")])
                #expect(inbound.map(\.target) == [table(partition)])
                #expect(try await introspector.foreignKeyConstraints(.from([table(partition)])).isEmpty)
            }
            #expect(try await introspector.tableRefs(in: .schemas([Self.shop])) == [table("child"), table("parent")])
        }
    }

    // MARK: - Names and unique keys

    @Test(arguments: TestServer.postgresFamily)
    func namesWithCommasQuotesAndCapitalsAreReadWhole(server: TestServer) async throws {
        try await withSchema(server, [
            #"CREATE TABLE "Or,der ""x"" it's" ("Na,me" int, "q""Q'" int, PRIMARY KEY ("Na,me", "q""Q'"))"#,
            #"""
            CREATE TABLE "Li,ne" ("a,b" int, "c\d" int,
                CONSTRAINT "f,k ""1""" FOREIGN KEY ("a,b", "c\d") REFERENCES "Or,der ""x"" it's")
            """#,
            #"CREATE TABLE "caf\#u{E9}" (id int PRIMARY KEY)"#, #"CREATE TABLE "cafe\#u{301}" (id int PRIMARY KEY)"#,
            #"CREATE TABLE guest (at int CONSTRAINT at REFERENCES "cafe\#u{301}")"#,
        ]) { connection in
            let introspector = connection.introspector
            let parent = table(#"Or,der "x" it's"#)
            #expect(try await introspector.foreignKeyConstraints(.touching([parent])) == [
                key(#"f,k "1""#, table("Li,ne"), parent, [("a,b", "Na,me"), (#"c\d"#, #"q"Q'"#)]),
            ])
            let detail = try #require(try await introspector.tableDetails([parent]).first)
            #expect(detail.uniqueKeys?.map(\.columns) == [["Na,me", #"q"Q'"#]])
            // PostgreSQL keeps the two Unicode forms of `é` as two names.
            #expect(try await introspector.foreignKeyConstraints(.touching([table("caf\u{E9}")])).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([table("cafe\u{301}")])).count == 1)
        }
    }

    /// An index is read backward as well, so all columns may be descending.
    @Test(arguments: TestServer.postgresFamily)
    func aKeyTellsWhetherItsIndexHasTheRowsInOrder(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE t (a int, b int, c text)",
            "CREATE UNIQUE INDEX backward ON t (a DESC, b DESC)",
            "CREATE UNIQUE INDEX bytes ON t (c text_pattern_ops)",
            #"CREATE UNIQUE INDEX collated ON t (c COLLATE "C")"#,
            "CREATE UNIQUE INDEX forward ON t (a, c)",
            "CREATE UNIQUE INDEX mixed ON t (a, b DESC)",
            "CREATE UNIQUE INDEX nulls ON t (b NULLS FIRST)",
        ]) { connection in
            let detail = try #require(try await connection.introspector.tableDetails([table("t")]).first)
            let keys = try #require(detail.uniqueKeys)
            #expect(keys.map(\.name) == ["backward", "bytes", "collated", "forward", "mixed", "nulls"])
            #expect(keys.map(\.isUnordered) == [false, true, true, false, true, true])
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func onlyIndexesOverEveryRowAndWholeColumnsAreUniqueKeys(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE t (id int PRIMARY KEY, a int UNIQUE DEFERRABLE, b int, c int, d int)",
            "CREATE UNIQUE INDEX whole ON t (c, b) INCLUDE (d)",
            "CREATE UNIQUE INDEX part ON t (b) WHERE c > 0",
            "CREATE UNIQUE INDEX expression ON t (d, (b + 1))",
            "CREATE INDEX plain ON t (d)",
            "CREATE TABLE split (id int, k int) PARTITION BY RANGE (id)",
            "CREATE TABLE split_low PARTITION OF split FOR VALUES FROM (0) TO (10)",
            // Not valid until every partition has an index of its own.
            "CREATE UNIQUE INDEX unfinished ON ONLY split (id)",
        ]) { connection in
            let details = try await connection.introspector.tableDetails([table("t"), table("split")])
            #expect(details.map(\.uniqueKeys) == [
                [
                    UniqueKey(name: "t_a_key", columns: ["a"]), UniqueKey(name: "t_pkey", columns: ["id"]),
                    UniqueKey(name: "whole", columns: ["c", "b"]),
                ],
                [],
            ])
        }
    }

    // MARK: - Privileges

    /// The catalog is open to every role, so a diagram drawn by one that may
    /// read none of the tables is complete.
    @Test(arguments: TestServer.postgresFamily)
    func aRoleWithoutPrivilegesReadsEveryKey(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE parent (id int PRIMARY KEY)", "CREATE TABLE child (p int CONSTRAINT p REFERENCES parent)",
            "DROP ROLE IF EXISTS \(Self.role)", "CREATE ROLE \(Self.role) LOGIN PASSWORD 'berrypass'",
        ]) { owner in
            let reader = try await connect(server, as: Self.role, password: "berrypass")
            do {
                await #expect(throws: DriverError.self) { _ = try await reader.queryAll("SELECT * FROM \(Self.shop).child") }
                let introspector = reader.introspector
                let p = key("p", table("child"), table("parent"), [("p", "id")])
                #expect(try await introspector.foreignKeyConstraints(.touching([table("parent")])) == [p])
                #expect(try await introspector.foreignKeyConstraints(.from([table("child")])) == [p])
                #expect(try await introspector.tableDetails([table("parent")]).first?.uniqueKeys?.count == 1)
            } catch {
                await reader.close()
                _ = try? await owner.queryAll("DROP ROLE \(Self.role)")
                throw error
            }
            await reader.close()
            _ = try await owner.queryAll("DROP ROLE \(Self.role)")
        }
    }

    // MARK: - Views

    /// Read by a role with no privilege on any of them, since the catalog is
    /// open to every role.
    @Test(arguments: TestServer.postgresFamily)
    func everyTableAndViewAViewReadsIsListed(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE orders (id int PRIMARY KEY, total int)", "CREATE TABLE \(Self.sales).orders (id int PRIMARY KEY)",
            "CREATE VIEW recent AS SELECT o.id, o.total FROM orders o JOIN \(Self.sales).orders s ON s.id = o.id",
            "CREATE VIEW top AS WITH t AS (SELECT * FROM recent) SELECT id FROM t WHERE EXISTS (SELECT 1 FROM orders)",
            "CREATE MATERIALIZED VIEW kept AS SELECT * FROM top",
            "CREATE VIEW nothing AS SELECT 1 AS one",
            "DROP ROLE IF EXISTS \(Self.role)", "CREATE ROLE \(Self.role) LOGIN PASSWORD 'berrypass'",
        ]) { owner in
            let reader = try await connect(server, as: Self.role, password: "berrypass")
            let read: Result<[ViewSources], any Error>
            do {
                read = .success(try await reader.introspector.viewSources(scope: .schemas([Self.shop])))
            } catch {
                read = .failure(error)
            }
            await #expect { _ = try await reader.queryAll("SELECT * FROM \(Self.shop).orders") } throws: {
                ($0 as? DriverError)?.isRefusal == true
            }
            await reader.close()
            _ = try await owner.queryAll("DROP ROLE \(Self.role)")
            let views = try read.get().map { ($0.view, Set($0.sources)) }
            #expect(Dictionary(uniqueKeysWithValues: views) == [
                table("recent"): [table("orders"), table("orders", in: Self.sales)],
                table("top"): [table("recent"), table("orders")],
                table("kept"): [table("top")],
                table("nothing"): [],
            ])
        }
    }
}
