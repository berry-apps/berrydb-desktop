import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Runs on every SQL Server that is set, each test in a database of its own;
/// skipped when none is. Serialized as `SQLServerFamilySmokeTests` is, and
/// named so that the same step of `scripts/test-docker.sh` runs it.
@Suite("Whole foreign keys on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerForeignKeyConstraintTests {
    private static let database = "bd_keys"

    /// Creates `schema` in an empty database, one batch per element, and
    /// drops it afterwards, also when `body` throws.
    private func withSchema(
        _ server: TestServer, _ schema: [String], _ body: (SQLServerConnection) async throws -> Void
    ) async throws {
        let connection = try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: "master"
        ))
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in connection.execute(sql) {} }
        }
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
            try await exec(drops + ["CREATE DATABASE \(Self.database)", "USE \(Self.database)", "CREATE SCHEMA sales"])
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

    private func table(_ name: String, in schema: String = "dbo") -> TableRef { TableRef(database: schema, name: name) }

    private func key(
        _ name: String, _ source: TableRef, _ target: TableRef, _ pairs: [(String, String?)],
        onDelete: ForeignKeyAction = .noAction, onUpdate: ForeignKeyAction = .noAction
    ) -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: source, target: target, name: name, ordinal: 0,
            pairs: pairs.map { .init(column: $0.0, referencedColumn: $0.1) },
            onDelete: onDelete, onUpdate: onUpdate, isEnforced: true, isValidated: true
        )
    }

    // MARK: - Keys

    @Test(arguments: TestServer.sqlServerFamily)
    func eachReachReadsItsOwnKeys(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE customers (a int, b int, PRIMARY KEY (b, a))",
            """
            CREATE TABLE addresses (id int PRIMARY KEY, x int, y int,
                CONSTRAINT owner FOREIGN KEY (y, x) REFERENCES customers (b, a) ON DELETE CASCADE ON UPDATE SET NULL)
            """,
            """
            CREATE TABLE sales.orders (id int PRIMARY KEY,
                shipping int CONSTRAINT shipping REFERENCES addresses (id) ON DELETE SET DEFAULT,
                billing int CONSTRAINT billing REFERENCES addresses (id))
            """,
            "CREATE TABLE tree (id int PRIMARY KEY, up int CONSTRAINT up REFERENCES tree (id))",
        ]) { (connection) async throws -> Void in
            let introspector = connection.introspector
            let orders = table("orders", in: "sales")
            let owner = key("owner", table("addresses"), table("customers"), [("y", "b"), ("x", "a")], onDelete: .cascade, onUpdate: .setNull)
            let shipping = key("shipping", orders, table("addresses"), [("shipping", "id")], onDelete: .setDefault)
            let billing = key("billing", orders, table("addresses"), [("billing", "id")])
            let up = key("up", table("tree"), table("tree"), [("up", "id")])

            #expect(try await introspector.foreignKeyConstraints(.touching([table("addresses")])) == [owner, billing, shipping])
            #expect(try await introspector.foreignKeyConstraints(.from([TableRef(name: "addresses"), orders])) == [owner, billing, shipping])
            #expect(try await introspector.foreignKeyConstraints(.from([table("customers")])).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([table("tree")])) == [up])
            #expect(try await introspector.foreignKeyConstraints(.inScope(.schemas(["dbo"]))) == [owner, up])
            #expect(try await introspector.foreignKeyConstraints(.inScope(.allUserSchemas)) == [owner, up, billing, shipping])
            #expect(try await introspector.foreignKeyConstraints(.inScope(.schemas([]))).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([])).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([table("nowhere")])).isEmpty)
            #expect(try await introspector.tableRefs(in: .schemas(["sales"])) == [orders])
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aKeySaysWhatItsServerDoesNotCheck(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE parent (id int PRIMARY KEY)", "CREATE TABLE child (a int, b int, c int)",
            "ALTER TABLE child ADD CONSTRAINT plain FOREIGN KEY (a) REFERENCES parent (id)",
            "ALTER TABLE child WITH NOCHECK ADD CONSTRAINT late FOREIGN KEY (b) REFERENCES parent (id)",
            "ALTER TABLE child ADD CONSTRAINT stopped FOREIGN KEY (c) REFERENCES parent (id)",
            "ALTER TABLE child NOCHECK CONSTRAINT stopped",
        ]) { connection in
            let keys = try await connection.introspector.foreignKeyConstraints(.touching([table("parent")]))
            #expect(keys.map(\.name) == ["late", "plain", "stopped"])
            #expect(keys.map(\.isEnforced) == [true, true, false])
            #expect(keys.map(\.isValidated) == [false, true, false])
        }
    }

    // MARK: - Names and unique keys

    @Test(arguments: TestServer.sqlServerFamily)
    func namesWithCommasQuotesAndCapitalsAreReadWhole(server: TestServer) async throws {
        try await withSchema(server, [
            #"CREATE TABLE [Or,der "x" it's.a]]b] ([Na,me] int, [q"Q'] int, PRIMARY KEY ([Na,me], [q"Q']))"#,
            #"""
            CREATE TABLE [Li,ne] ([a,b] int, [c\d] int,
                CONSTRAINT [f,k "1"] FOREIGN KEY ([a,b], [c\d]) REFERENCES [Or,der "x" it's.a]]b])
            """#,
        ]) { connection in
            let introspector = connection.introspector
            let parent = table(#"Or,der "x" it's.a]b"#)
            #expect(try await introspector.foreignKeyConstraints(.touching([parent])) == [
                key(#"f,k "1""#, table("Li,ne"), parent, [("a,b", "Na,me"), (#"c\d"#, #"q"Q'"#)]),
            ])
            let detail = try #require(try await introspector.tableDetails([parent]).first)
            #expect(detail.uniqueKeys?.map(\.columns) == [["Na,me", #"q"Q'"#]])
        }
    }

    /// An index is read backward as well, so all columns may be descending.
    @Test(arguments: TestServer.sqlServerFamily)
    func aKeyTellsWhetherItsIndexHasTheRowsInOrder(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE t (a int, b int)",
            "CREATE UNIQUE INDEX backward ON t (a DESC, b DESC)",
            "CREATE UNIQUE INDEX forward ON t (a, b)",
            "CREATE UNIQUE INDEX mixed ON t (a, b DESC)",
        ]) { connection in
            let detail = try #require(try await connection.introspector.tableDetails([table("t")]).first)
            #expect(detail.uniqueKeys == [
                UniqueKey(name: "backward", columns: ["a", "b"]), UniqueKey(name: "forward", columns: ["a", "b"]),
                UniqueKey(name: "mixed", columns: ["a", "b"], isUnordered: true),
            ])
        }
    }

    /// Each partition has its rows in order, and the table has them only when
    /// the first column of the key divides it.
    @Test(arguments: TestServer.sqlServerFamily)
    func aKeyOfAPartitionedTableIsInOrderByItsFirstColumn(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE PARTITION FUNCTION days (int) AS RANGE RIGHT FOR VALUES (10, 20)",
            "CREATE PARTITION SCHEME by_day AS PARTITION days ALL TO ([PRIMARY])",
            "CREATE TABLE t (id int NOT NULL, day int NOT NULL, CONSTRAINT t_pk PRIMARY KEY (id, day) ON by_day (day))",
            "CREATE UNIQUE INDEX by_first ON t (day, id) ON by_day (day)",
            "CREATE UNIQUE INDEX undivided ON t (id, day) ON [PRIMARY]",
        ]) { connection in
            let detail = try #require(try await connection.introspector.tableDetails([table("t")]).first)
            #expect(detail.uniqueKeys == [
                UniqueKey(name: "by_first", columns: ["day", "id"]), UniqueKey(name: "t_pk", columns: ["id", "day"], isUnordered: true),
                UniqueKey(name: "undivided", columns: ["id", "day"]),
            ])
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func onlyIndexesOverEveryRowAreUniqueKeys(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE t (id int CONSTRAINT t_pk PRIMARY KEY, a int CONSTRAINT t_a UNIQUE, b int, c int, d int)",
            "CREATE UNIQUE INDEX whole ON t (c, b) INCLUDE (d)",
            "CREATE UNIQUE INDEX part ON t (b) WHERE c > 0",
            "CREATE UNIQUE INDEX stopped ON t (d)",
            "ALTER INDEX stopped ON t DISABLE",
            "CREATE INDEX plain ON t (d)",
        ]) { connection in
            let detail = try #require(try await connection.introspector.tableDetails([table("t")]).first)
            #expect(detail.uniqueKeys == [
                UniqueKey(name: "t_a", columns: ["a"]), UniqueKey(name: "t_pk", columns: ["id"]),
                UniqueKey(name: "whole", columns: ["c", "b"]),
            ])
        }
    }

    // MARK: - Privileges

    /// `EXECUTE AS USER` gives the session the permissions of that user, the
    /// visibility of the catalog included.
    @Test(arguments: TestServer.sqlServerFamily)
    func aKeyToATableTheUserMayNotSeeHasAnUnknownParent(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE parent (id int PRIMARY KEY)",
            "CREATE TABLE child (p int CONSTRAINT p REFERENCES parent (id) ON DELETE CASCADE)",
            "CREATE USER child_reader WITHOUT LOGIN", "GRANT SELECT ON child TO child_reader",
            "CREATE USER parent_reader WITHOUT LOGIN", "GRANT SELECT ON parent TO parent_reader",
        ]) { (connection) async throws -> Void in
            func read(as user: String, _ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
                for try await _ in connection.execute("EXECUTE AS USER = '\(user)'") {}
                let keys = try await connection.introspector.foreignKeyConstraints(reach)
                for try await _ in connection.execute("REVERT") {}
                return keys
            }
            let hidden = key("p", table("child"), ForeignKeyConstraint.unknownTarget, [("p", nil)], onDelete: .cascade)
            #expect(!hidden.isTargetKnown)
            #expect(try await read(as: "child_reader", .touching([table("child")])) == [hidden])
            #expect(try await read(as: "child_reader", .inScope(.allUserSchemas)) == [hidden])
            // Nothing in the answer says that a key is missing here.
            #expect(try await read(as: "parent_reader", .touching([table("parent")])).isEmpty)
            #expect(try await connection.introspector.foreignKeyConstraints(.from([table("child")])).first?.isTargetKnown == true)
        }
    }

    // MARK: - Views

    @Test(arguments: TestServer.sqlServerFamily)
    func everyTableAndViewAViewReadsIsListed(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE orders (id int PRIMARY KEY, total int)", "CREATE TABLE sales.orders (id int PRIMARY KEY)",
            "CREATE TABLE gone (id int)",
            "CREATE FUNCTION dbo.twice (@n int) RETURNS int AS BEGIN RETURN @n * 2 END",
            "CREATE VIEW recent AS SELECT o.id, dbo.twice(o.total) AS t FROM orders o JOIN sales.orders s ON s.id = o.id",
            "CREATE SYNONYM alias FOR sales.orders",
            "CREATE VIEW sales.wide AS SELECT r.id FROM dbo.recent r JOIN dbo.alias a ON a.id = r.id",
            "CREATE VIEW own AS SELECT id FROM \(Self.database).sales.wide",
            "CREATE VIEW far AS SELECT database_id FROM msdb.dbo.suspect_pages",
            "CREATE VIEW stale AS SELECT id FROM gone", "DROP TABLE gone",
            "CREATE VIEW bound WITH SCHEMABINDING AS SELECT id, total FROM dbo.orders",
            "CREATE VIEW nothing AS SELECT 1 AS one",
            "CREATE USER child_reader WITHOUT LOGIN", "GRANT SELECT TO child_reader",
        ]) { (connection) async throws -> Void in
            let introspector = connection.introspector
            let views = try await introspector.viewSources(scope: .allUserSchemas).map { ($0.view, Set($0.sources)) }
            #expect(Dictionary(uniqueKeysWithValues: views) == [
                table("recent"): [table("orders"), table("orders", in: "sales")],
                table("wide", in: "sales"): [table("recent"), table("orders", in: "sales")],
                table("own"): [table("wide", in: "sales")],
                table("far"): [table("suspect_pages", in: "msdb.dbo")],
                table("stale"): [table("gone")],
                table("bound"): [table("orders")],
                table("nothing"): [],
            ])
            // Without `VIEW DEFINITION` the names are missing, and a view
            // must not read as one that uses no table.
            for try await _ in connection.execute("EXECUTE AS USER = 'child_reader'") {}
            let hidden: Result<[ViewSources], any Error>
            do {
                hidden = .success(try await introspector.viewSources(scope: .allUserSchemas))
            } catch {
                hidden = .failure(error)
            }
            await #expect { for try await _ in connection.execute("DELETE FROM sales.orders") {} } throws: {
                ($0 as? DriverError)?.isRefusal == true
            }
            for try await _ in connection.execute("REVERT") {}
            #expect(try hidden.get().isEmpty)
        }
    }
}
