import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

@Suite("Options of a Postgres table or view")
struct PostgresTableOptionsTests {
    private func options(_ kind: String, _ written: [String] = [], isUnlogged: Bool = false, isSecured: Bool = false) -> [String] {
        PostgresIntrospector.options(of: PostgresCatalog.Relation(
            oid: 1, schema: "s", name: "r", kind: kind, isUnlogged: isUnlogged, options: written, hasRowSecurity: isSecured
        ))
    }

    @Test func aFlagOfAViewReadsTheSameHoweverItWasTyped() {
        #expect(options("v", ["security_invoker=on"]) == options("v", ["security_invoker=TRUE"]))
        #expect(options("v", ["security_invoker=off", "check_option=local"]) == ["check_option=local"])
        #expect(options("v").isEmpty)
    }

    @Test func aReleaseIsOneNumberSincePostgres10() {
        #expect(PostgresIntrospector.release(160_016) == "16" && PostgresIntrospector.release(100_000) == "10")
        #expect(PostgresIntrospector.release(90_624) == "9.6" && PostgresIntrospector.release(0) == nil)
    }

    @Test func aDefaultCollationNamesItsProvider() {
        func collation(_ provider: String?, _ collate: String, _ ctype: String, _ locale: String? = nil) -> String? {
            PostgresIntrospector.collation(provider: provider, collate: collate, ctype: ctype, locale: locale, rules: nil)
        }
        #expect(collation("c", "en_US.utf8", "en_US.utf8") == collation(nil, "en_US.UTF-8", "en_US.UTF-8"))
        #expect(collation("c", "C", "en_US.UTF-8") == "C, LC_CTYPE en_US.UTF-8")
        #expect(collation("i", "C", "C", "de") == "ICU de, C" && collation("b", "C", "C", "C.UTF-8") == "builtin C.UTF-8, C")
    }

    @Test func aPartitionedTableTellsItsKey() {
        var relation = PostgresCatalog.Relation(oid: 1, schema: "s", name: "r", kind: "p")
        relation.partitionKey = "RANGE (at)"
        #expect(PostgresIntrospector.options(of: relation) == ["PARTITION BY RANGE (at)"])
    }

    @Test func howATableIsStoredIsNoOption() {
        #expect(options("r", ["fillfactor=70"]).isEmpty)
        // That it is a materialized view is one, since it is listed as a view.
        #expect(options("m", ["fillfactor=70"]) == ["MATERIALIZED"])
        #expect(options("r", isUnlogged: true, isSecured: true) == ["UNLOGGED", "ROW LEVEL SECURITY"])
    }
}

/// Runs on every PostgreSQL server that is set; skipped when none is.
@Suite("Rules of a table on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresTableRulesTests {
    private static let schema = "bd_rules"

    private func ref(_ name: String) -> TableRef { TableRef(database: Self.schema, name: name) }

    @Test(arguments: TestServer.postgresFamily)
    func everyRuleIsRead(server: TestServer) async throws {
        let connection = try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "rules", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in connection.execute(sql) {} }
        }
        let drop = "DROP SCHEMA IF EXISTS \(Self.schema) CASCADE"
        do {
            try await exec([
                drop, "CREATE SCHEMA \(Self.schema)", "SET search_path = \(Self.schema)",
                "CREATE TABLE p (a int, b int, PRIMARY KEY (b, a))",
                """
                CREATE TABLE t (
                    id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, x text COLLATE "C", y int, z int DEFAULT 1,
                    twice int GENERATED ALWAYS AS (y * 2) STORED, during int4range,
                    CONSTRAINT pair UNIQUE (y, x),
                    CONSTRAINT apart EXCLUDE USING gist (during WITH &&),
                    CONSTRAINT up FOREIGN KEY (y, z) REFERENCES p (b, a) ON DELETE CASCADE ON UPDATE SET NULL)
                """,
                "ALTER TABLE t ADD CONSTRAINT positive CHECK (y > 0) NOT VALID",
                "COMMENT ON COLUMN t.x IS 'it''s'",
                "CREATE INDEX parts ON t (lower(x) text_pattern_ops, y DESC, z NULLS FIRST, x COLLATE \"POSIX\") INCLUDE (id) WHERE z > 1",
                "CREATE VIEW checked WITH (security_barrier = on) AS SELECT id FROM t WHERE id > 1 WITH CASCADED CHECK OPTION",
                "ALTER TABLE p ENABLE ROW LEVEL SECURITY", "CREATE TABLE parted (at date) PARTITION BY RANGE (at)",
                "CREATE VIEW v AS SELECT id FROM t", "CREATE MATERIALIZED VIEW m AS SELECT id FROM t",
            ])
            let introspector = PostgresIntrospector(connection: connection)
            let all = try await introspector.tableRules([ref("t"), ref("v"), ref("m"), ref("p"), ref("gone")])
            #expect(Set(all.keys) == Set(["t", "v", "m", "p"].map(ref)))
            #expect(all[ref("v")]?.viewText?.contains("SELECT") == true && all[ref("m")]?.viewText?.contains("SELECT") == true)

            let number = try #require(try await connection.queryAll("SELECT current_setting('server_version_num')::bigint").first?.integer(0))
            #expect(all[ref("v")]?.viewRelease != nil && all[ref("v")]?.viewRelease == PostgresIntrospector.release(number))
            #expect(all[ref("t")]?.viewRelease == nil)
            #expect(all[ref("v")]?.options == nil && all[ref("t")]?.options == nil && all[ref("p")]?.options == ["ROW LEVEL SECURITY"])
            let checked = try await introspector.tableRules([ref("checked")])
            #expect(checked[ref("checked")]?.options == ["check_option=cascaded", "security_barrier=true"])
            let parted = try await introspector.tableRules([ref("parted")])
            #expect(parted[ref("parted")]?.options == ["PARTITION BY RANGE (at)"])

            let facts = try await introspector.catalogFacts(scope: .allUserSchemas)
            #expect(facts.database == server.database && facts.collation?.isEmpty == false && facts.seesEverything)

            let table = try #require(all[ref("t")])
            let columns = Dictionary(uniqueKeysWithValues: table.columns.map { ($0.name, $0) })
            #expect(Set(columns.keys) == ["id", "x", "twice"])
            #expect(columns["id"]?.identity == "GENERATED ALWAYS AS IDENTITY")
            #expect(columns["x"]?.collation == "pg_catalog.\"C\"" && columns["x"]?.comment == "it's")
            #expect(columns["twice"]?.expression == "(y * 2)" && columns["twice"]?.generation == .stored)

            let constraints = Dictionary(uniqueKeysWithValues: table.constraints.map { ($0.name ?? "", $0) })
            #expect(Set(constraints.keys) == ["t_pkey", "pair", "apart", "positive"])
            #expect(constraints["pair"]?.columns == ["y", "x"] && constraints["pair"]?.definition == "UNIQUE (y, x)")
            #expect(constraints["apart"]?.kind == .exclusion)
            #expect(constraints["apart"]?.definition?.hasPrefix("EXCLUDE USING gist") == true)
            #expect(constraints["positive"]?.definition?.hasPrefix("CHECK ((y > 0))") == true)
            #expect(constraints["positive"]?.isValidated == false && constraints["positive"]?.isEnforced == true)

            let index = try #require(table.indexes.first { $0.name == "parts" })
            #expect(index.method == "btree")
            #expect(index.included == ["id"])
            #expect(index.filter == "(z > 1)")
            #expect(!index.isUnique)
            // `lower(x)` has the collation of `x`.
            #expect(index.parts == [
                .init("lower(x)", isExpression: true, options: "COLLATE pg_catalog.\"C\" text_pattern_ops"), .init("y", options: "DESC"),
                .init("z", options: "NULLS FIRST"), .init("x", options: "COLLATE pg_catalog.\"POSIX\""),
            ])

            // With a path that finds the table, its schema is left out. In the
            // transaction of a pass it is there whatever the path is.
            #expect(all[ref("v")]?.viewText?.contains("\(Self.schema).t") == false)
            _ = await connection.boundEachStatement(by: .seconds(30))
            let inScope = try await introspector.withCatalogReads { try await introspector.tableRules([ref("v")]) }
            #expect(inScope[ref("v")]?.viewText?.contains("\(Self.schema).t") == true)
            #expect(try await connection.queryAll("SHOW search_path").first?.text(0) == Self.schema)

            let key = try #require(table.foreignKeys.first)
            #expect(key.name == "up")
            #expect(key.columns == ["y", "z"])
            #expect(key.referencedColumns == ["b", "a"])
            #expect(key.onDelete == "CASCADE")
            #expect(key.onUpdate == "SET NULL")
            #expect(key.isEnforced == true)
            #expect(key.isValidated == true)
        } catch {
            try? await exec([drop])
            await connection.close()
            throw error
        }
        try await exec([drop])
        await connection.close()
    }
}
