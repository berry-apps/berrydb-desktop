import BerryCore
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Testing

@testable import BerryGraph

/// PostgreSQL 15 and older write `SELECT t.id FROM t` for the view that 16
/// and newer write as `SELECT id FROM t`.
@Suite("Views written by two releases of PostgreSQL")
struct ColumnPrefixTests {
    private struct Shown { let isEqual: Bool, texts: [String?], shared: Set<SchemaComparison.SharedName> }

    /// Compares one view of two servers, each text with its release.
    private func compare(
        _ one: (text: String, release: String?), _ other: (text: String, release: String?), _ engine: SchemaSnapshot.Engine = .postgres,
        schemas: [String] = ["public", "public"], tables: [String] = ["t"]
    ) throws -> Shown {
        func side(_ schema: String, _ query: (text: String, release: String?)) -> SchemaSnapshot {
            let view = Compared.view("v", in: schema, query.text, release: query.release)
            return Compared.snapshot(engine, tables.map { Compared.table($0, in: schema, [Compared.column("id")]) } + [view])
        }
        let result = try SchemaComparison(
            source: side(schemas[0], one), target: side(schemas[1], other),
            settings: .init(sourceSchemas: [schemas[0]], targetSchemas: [schemas[1]])
        )
        let entry = try #require(result.entries.first { $0.id.name == "v" })
        return Shown(
            isEqual: entry.outcome == .equal, texts: SchemaComparison.Side.allCases.map { result.compared(entry, on: $0)?.rules?.viewText },
            shared: entry.shared
        )
    }

    /// In both directions. Equal views show the text of the source as its
    /// server wrote it, and others each their own. Both sides have the same
    /// schema, so its name is not left out.
    private func expect(_ old: String, _ new: String, areEqual: Bool, sourceLocation: SourceLocation = #_sourceLocation) throws {
        for (one, other) in [((old, "15"), (new, "16")), ((new, "19"), (old, "9.6"))] as [((String, String?), (String, String?))] {
            let shown = try compare(one, other)
            #expect(shown.isEqual == areEqual, sourceLocation: sourceLocation)
            #expect(shown.texts == [one.0, areEqual ? one.0 : other.0], sourceLocation: sourceLocation)
        }
    }

    /// From matview.out in
    /// https://github.com/postgres/postgres/tree/REL_15_STABLE/src/test/regress/expected
    /// and in REL_16_STABLE.
    @Test(arguments: [
        (" SELECT mvtest_tv.type,\n    mvtest_tv.totamt\n   FROM mvtest_tv\n  ORDER BY mvtest_tv.type;",
         " SELECT type,\n    totamt\n   FROM mvtest_tv\n  ORDER BY type;"),
        (" SELECT sum(mvtest_tvm.totamt) AS grandtot\n   FROM mvtest_mvschema.mvtest_tvm;",
         " SELECT sum(totamt) AS grandtot\n   FROM mvtest_mvschema.mvtest_tvm;"),
    ])
    func theTextsOfTwoReleasesAreOneView(old: String, new: String) throws {
        try expect(old, new, areEqual: true)
    }

    @Test(arguments: [
        // An alias, names in quotes, ONLY, and the last clause without a semicolon.
        ("SELECT o.id FROM public.t o WHERE (o.id > 1)", "SELECT id FROM public.t o WHERE (id > 1)"),
        (#"SELECT "My t"."My id" FROM public."My t";"#, #"SELECT "My id" FROM public."My t";"#),
        ("SELECT t.id FROM ONLY public.t LIMIT 5;", "SELECT id FROM ONLY public.t LIMIT 5;"),
        // Places inside of parentheses and brackets, and a comparison with FROM.
        ("SELECT ARRAY[t.a, t.b] AS c, COALESCE(t.d, 0) AS d, EXTRACT(year FROM t.e) AS y, (t.f).g AS g FROM public.t;",
         "SELECT ARRAY[a, b] AS c, COALESCE(d, 0) AS d, EXTRACT(year FROM e) AS y, (f).g AS g FROM public.t;"),
        ("SELECT (t.a IS DISTINCT FROM t.b) AS c, t.d IS DISTINCT FROM 1 AS e FROM public.t;",
         "SELECT (a IS DISTINCT FROM b) AS c, d IS DISTINCT FROM 1 AS e FROM public.t;"),
        ("SELECT t.a, count(*) AS n FROM public.t GROUP BY t.a HAVING (max(t.b) > 1);", "SELECT a, count(*) AS n FROM public.t GROUP BY a HAVING (max(b) > 1);"),
        ("SELECT count(*) FILTER (WHERE (t.a > 1)) AS n FROM public.t;", "SELECT count(*) FILTER (WHERE (a > 1)) AS n FROM public.t;"),
        ("SELECT sum(t.a) OVER w AS s FROM public.t WINDOW w AS (PARTITION BY t.b ORDER BY t.c);",
         "SELECT sum(a) OVER w AS s FROM public.t WINDOW w AS (PARTITION BY b ORDER BY c);"),
        // An operator and a function in a schema that is called like the relation.
        ("SELECT t.a OPERATOR(t.+) t.total(t.b) AS x FROM t.t;", "SELECT a OPERATOR(t.+) t.total(b) AS x FROM t.t;"),
        // The whole row keeps the name in every release.
        ("SELECT t.*::public.t AS r, t.id FROM public.t;", "SELECT t.*::public.t AS r, id FROM public.t;"),
        // So a bare name is the column that is called like the relation.
        ("SELECT t.t, t.*::public.t AS r FROM public.t ORDER BY t.t;", "SELECT t, t.*::public.t AS r FROM public.t ORDER BY t;"),
        ("SELECT (t.t).f AS x FROM public.t;", "SELECT (t).f AS x FROM public.t;"),
        // An inner query keeps its prefixes, also those that name the outer
        // relation, and one on a relation of the same name. rules.out of the
        // two releases has the view on pg_authid.
        ("SELECT pg_authid.rolname AS groname, ARRAY( SELECT m.member FROM pg_auth_members m WHERE (m.roleid = pg_authid.oid)) AS grolist FROM pg_authid;",
         "SELECT rolname AS groname, ARRAY( SELECT m.member FROM pg_auth_members m WHERE (m.roleid = pg_authid.oid)) AS grolist FROM pg_authid;"),
        ("SELECT t.id FROM public.t WHERE (EXISTS ( SELECT 1 FROM public.b WHERE (b.x = t.id)));",
         "SELECT id FROM public.t WHERE (EXISTS ( SELECT 1 FROM public.b WHERE (b.x = t.id)));"),
        ("SELECT t.id, ( SELECT max(b.x) AS max FROM public.b WHERE (b.y = t.id)) AS most FROM public.t;",
         "SELECT id, ( SELECT max(b.x) AS max FROM public.b WHERE (b.y = t.id)) AS most FROM public.t;"),
        ("SELECT t.id FROM public.t WHERE (t.id IN ( SELECT t_1.x FROM public.b t_1 WHERE (t_1.y = t.id)));",
         "SELECT id FROM public.t WHERE (id IN ( SELECT t_1.x FROM public.b t_1 WHERE (t_1.y = t.id)));"),
        ("SELECT t.id FROM public.t WHERE (t.id IN ( SELECT t.x FROM public.b t));", "SELECT id FROM public.t WHERE (id IN ( SELECT t.x FROM public.b t));"),
        ("SELECT t.id FROM public.t WHERE (t.id IN ( SELECT u.id FROM public.u));", "SELECT id FROM public.t WHERE (id IN ( SELECT u.id FROM public.u));"),
        ("WITH w AS ( SELECT u.id FROM public.u) SELECT w.id FROM w;", "WITH w AS ( SELECT u.id FROM public.u) SELECT id FROM w;"),
        ("WITH w AS MATERIALIZED ( SELECT u.id FROM public.u) SELECT w.id FROM w;", "WITH w AS MATERIALIZED ( SELECT u.id FROM public.u) SELECT id FROM w;"),
        ("WITH RECURSIVE w(n) AS ( SELECT 1 UNION ALL SELECT (w_1.n + 1) FROM w w_1 WHERE (w_1.n < 5)) SELECT w.n FROM w;",
         "WITH RECURSIVE w(n) AS ( SELECT 1 UNION ALL SELECT (w_1.n + 1) FROM w w_1 WHERE (w_1.n < 5)) SELECT n FROM w;"),
        // A column whose name an output column has too: with the prefix only
        // where the query sorts by it alone.
        ("SELECT t.a AS b, t.b AS a FROM public.t ORDER BY t.a;", "SELECT a AS b, b AS a FROM public.t ORDER BY t.a;"),
        ("SELECT DISTINCT ON (t.a) t.a AS b, lower(t.b) AS a FROM public.t ORDER BY t.a, (lower(t.a));",
         "SELECT DISTINCT ON (t.a) a AS b, lower(b) AS a FROM public.t ORDER BY t.a, (lower(a));"),
        ("SELECT t.a AS b, row_number() OVER (PARTITION BY t.b ORDER BY t.c) AS n FROM public.t;",
         "SELECT a AS b, row_number() OVER (PARTITION BY t.b ORDER BY c) AS n FROM public.t;"),
        ("SELECT lower(t.a) AS a, count(*) AS n FROM public.t GROUP BY t.a ORDER BY t.a;",
         "SELECT lower(a) AS a, count(*) AS n FROM public.t GROUP BY a ORDER BY t.a;"),
        // The same where a column or the relation is called `by`.
        ("SELECT t.by, t.b AS a, t.a AS x FROM public.t ORDER BY t.by, t.a;", "SELECT by, b AS a, a AS x FROM public.t ORDER BY by, t.a;"),
        ("SELECT by.b AS a, by.a AS x FROM public.by ORDER BY by.a;", "SELECT b AS a, a AS x FROM public.by ORDER BY by.a;"),
    ] as [(String, String)])
    func onePrefixedRelationIsNoDifference(old: String, new: String) throws {
        try expect(old, new, areEqual: true)
    }

    @Test(arguments: [
        // Another column.
        ("SELECT t.id FROM public.t;", "SELECT code FROM public.t;"),
        // Several relations, a join, a function, a query and names for the columns.
        ("SELECT t.id FROM public.t, public.u;", "SELECT id FROM public.t, public.u;"),
        ("SELECT t.id FROM (public.t JOIN public.u ON ((t.id = u.id)));", "SELECT id FROM (public.t JOIN public.u ON ((t.id = u.id)));"),
        ("SELECT t.id FROM public.t JOIN public.u ON true;", "SELECT id FROM public.t JOIN public.u ON true;"),
        ("SELECT t.id FROM public.t, LATERAL ( SELECT t.id AS x) l;", "SELECT id FROM public.t, LATERAL ( SELECT t.id AS x) l;"),
        ("SELECT f.n FROM public.f(1) f(n);", "SELECT n FROM public.f(1) f(n);"),
        ("SELECT s.id FROM ( SELECT u.id FROM public.u) s;", "SELECT id FROM ( SELECT u.id FROM public.u) s;"),
        ("SELECT x.a FROM public.t x(a, b);", "SELECT a FROM public.t x(a, b);"),
        ("SELECT t.id FROM public.t UNION SELECT u.id FROM public.u;", "SELECT id FROM public.t UNION SELECT u.id FROM public.u;"),
        ("SELECT t.id FROM public.t WHERE (t.id > 1) UNION ( SELECT u.id FROM public.u);",
         "SELECT id FROM public.t WHERE (id > 1) UNION ( SELECT u.id FROM public.u);"),
        // A prefix that is missing inside an inner query, where the name can
        // be a column of the inner relation.
        ("SELECT t.id FROM public.t WHERE (EXISTS ( SELECT 1 FROM public.b WHERE (b.x = t.id)));",
         "SELECT id FROM public.t WHERE (EXISTS ( SELECT 1 FROM public.b WHERE (b.x = id)));"),
        ("SELECT t.id, ( SELECT max(b.x) AS max FROM public.b WHERE (b.y = t.id)) AS most FROM public.t;",
         "SELECT id, ( SELECT max(b.x) AS max FROM public.b WHERE (b.y = id)) AS most FROM public.t;"),
        ("SELECT t.id FROM public.t WHERE (t.id IN ( SELECT t.x FROM public.b t));", "SELECT id FROM public.t WHERE (id IN ( SELECT x FROM public.b t));"),
        // Texts, also behind a bracket that a text holds, comments and dollar quotes.
        ("SELECT 't.id' AS x FROM public.t;", "SELECT 'id' AS x FROM public.t;"),
        ("SELECT ARRAY['a]t.id', 'b'] AS x FROM public.t;", "SELECT ARRAY['a]id', 'b'] AS x FROM public.t;"),
        (#"SELECT "t.id" FROM public.t;"#, "SELECT id FROM public.t;"),
        ("SELECT t.id /* t.id */ FROM public.t;", "SELECT id /* t.id */ FROM public.t;"),
        ("SELECT $$ t.id $$ AS x FROM public.t;", "SELECT $$ id $$ AS x FROM public.t;"),
        // What a schema that is called like the relation holds.
        ("SELECT t.total(1) AS x FROM t.t;", "SELECT total(1) AS x FROM t.t;"),
        ("SELECT 'a'::t.mood AS x FROM t.t;", "SELECT 'a'::mood AS x FROM t.t;"),
        ("SELECT (id COLLATE t.german) AS x FROM t.t;", "SELECT (id COLLATE german) AS x FROM t.t;"),
        ("SELECT XMLSERIALIZE(CONTENT t.a AS t.doc) AS x FROM t.t;", "SELECT XMLSERIALIZE(CONTENT a AS doc) AS x FROM t.t;"),
        ("SELECT (t.a OPERATOR(t.+) 1) AS x FROM t.t;", "SELECT (a OPERATOR(+) 1) AS x FROM t.t;"),
        ("SELECT id FROM t.t;", "SELECT id FROM t;"),
        ("SELECT t.id FROM t.u t;", "SELECT id FROM u t;"),
        // Which column it sorts by is open here: 16.0 to 16.4 left the prefix out.
        ("SELECT t.a AS b, t.b AS a FROM public.t ORDER BY t.a;", "SELECT a AS b, b AS a FROM public.t ORDER BY a;"),
        ("SELECT t.by, t.b AS a, t.a AS x FROM public.t ORDER BY t.by, t.a;", "SELECT by, b AS a, a AS x FROM public.t ORDER BY by, a;"),
    ] as [(String, String)])
    func whatThePrefixCanDecideStaysADifference(old: String, new: String) throws {
        try expect(old, new, areEqual: false)
    }

    /// Two releases on one side of the change write a prefix alike, so there
    /// it is a difference. So it is where a release is not known.
    @Test func onlyReleasesOnBothSidesOfTheChangeAreLevelled() throws {
        let (old, new) = ("SELECT t.id FROM public.t;", "SELECT id FROM public.t;")
        for (one, other) in [("15", "14"), ("16", "19"), ("19", "19"), (nil, "16"), ("15", nil), (nil, nil), ("16", "15")] as [(String?, String?)] {
            #expect(try !compare((old, one), (new, other)).isEqual, "\(one ?? "-") \(other ?? "-")")
        }
        #expect(try compare((old, "15"), (new, "16")).isEqual)
        #expect(try !compare((old, "5.7"), (new, "26.10"), .mysql).isEqual)
    }

    /// The schema has another name on the other side, and the table that of
    /// the schema.
    @Test func schemasOfDifferentNamesAreFollowedAsWell() throws {
        let names = ["dev", "staging"]
        #expect(try compare(("SELECT t.id FROM dev.t;", "14"), ("SELECT id FROM staging.t;", "17"), schemas: names).isEqual)
        #expect(try !compare(("SELECT t.id FROM dev.t;", "14"), ("SELECT id FROM dev.t;", "17"), schemas: names).isEqual)
        #expect(try compare(("SELECT dev.id FROM dev.dev;", "14"), ("SELECT id FROM staging.dev;", "17"), schemas: names, tables: ["dev"]).isEqual)
    }

    /// With a table `id` in a schema `t`, `t.id` can be that table.
    @Test func whatCanBeATableOfTheSchemaKeepsItsPrefix() throws {
        let (old, new) = ("SELECT t.id FROM t.t;", "SELECT id FROM s.t;")
        #expect(try compare((old, "15"), (new, "16"), schemas: ["t", "s"]).isEqual)
        #expect(try !compare((old, "15"), (new, "16"), schemas: ["t", "s"], tables: ["t", "id"]).isEqual)
    }

    @Test(arguments: ["security_barrier=true", "check_option=local"])
    func anOptionStaysADifferenceBesideTheTwoSpellings(option: String) throws {
        func side(_ query: String, _ release: String, _ options: [String]?) -> SchemaSnapshot {
            let view = Compared.view("v", query, release: release)
            var rules = view.rules
            rules?.options = options
            return Compared.snapshot(.postgres, [SchemaSnapshot.Object(key: view.key, definition: view.definition, rules: rules)])
        }
        let result = try SchemaComparison(
            source: side("SELECT t.id FROM public.t;", "15", nil), target: side("SELECT id FROM public.t;", "16", [option])
        )
        let entry = try #require(result.entries.first)
        #expect(entry.outcome == .different && entry.rules.map(\.part) == [.table])
    }

    /// The person is asked to look at the type that both use, so its schema
    /// stays in the text.
    @Test func whatBothShareKeepsItsSchemaInTheText() throws {
        let old = "SELECT t.code::public.citext AS code FROM public.t;", new = "SELECT code::public.citext AS code FROM tenant1.t;"
        let one = try compare((old, "15"), (new, "16"), schemas: ["public", "tenant1"])
        #expect(one.isEqual && one.shared == [.init(side: .source, name: "public.citext")])
        #expect(one.texts == Array(repeating: "SELECT t.code::public.citext AS code FROM t;", count: 2))
        let other = try compare((new, "16"), (old, "15"), schemas: ["tenant1", "public"])
        #expect(other.isEqual && other.shared == [.init(side: .target, name: "public.citext")])
        #expect(other.texts == Array(repeating: "SELECT code::public.citext AS code FROM t;", count: 2))
    }
}

/// Each pair of the servers that are set, in both directions; skipped when
/// none is. Only a pair with one server before 16 shows the two spellings.
@Suite("Views on two servers of PostgreSQL", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct ColumnPrefixServerTests {
    private static let schema = "bd_two_releases"
    private static let drop = "DROP SCHEMA IF EXISTS \(schema) CASCADE"

    private static let same = [
        "CREATE VIEW \(schema).plain AS SELECT id, total FROM \(schema).orders WHERE total > 1 ORDER BY id",
        "CREATE VIEW \(schema).aliased AS SELECT DISTINCT ON (code) o.id, coalesce(o.total, 0) AS sum, ARRAY[o.id, o.total] AS pair FROM \(schema).orders o",
        "CREATE VIEW \(schema).quoted AS SELECT \"My id\" FROM \(schema).\"My orders\"",
        "CREATE MATERIALIZED VIEW \(schema).kept AS SELECT code, sum(total) AS total FROM \(schema).orders GROUP BY code ORDER BY code",
        "CREATE VIEW \(schema).swapped AS SELECT id AS total, total AS id FROM \(schema).orders t ORDER BY t.id",
        "CREATE VIEW \(schema).listed AS SELECT id FROM \(schema).orders WHERE id IN (SELECT m.\"My id\" FROM \(schema).\"My orders\" m)",
        "CREATE VIEW \(schema).sorted AS WITH k AS (SELECT id AS by, total AS a, id AS b FROM \(schema).orders) SELECT by, b AS a, a AS x FROM k ORDER BY by, k.a",
        "CREATE VIEW \(schema).namesake AS WITH total AS (SELECT total FROM \(schema).orders) SELECT total FROM total",
        "CREATE VIEW \(schema).joined AS SELECT o.id FROM \(schema).orders o JOIN \(schema).\"My orders\" m ON m.\"My id\" = o.id",
        "CREATE VIEW \(schema).found AS SELECT id FROM \(schema).orders o WHERE EXISTS (SELECT 1 FROM \(schema).\"My orders\" m WHERE m.\"My id\" = o.id)",
        "CREATE VIEW \(schema).nested AS SELECT id, (SELECT max(o.\"My id\") FROM \(schema).\"My orders\" o) AS most FROM \(schema).orders o",
    ]
    /// One on a function.
    private static let different = [
        "CREATE VIEW \(schema).counted AS SELECT n FROM generate_series(1, 3) s(n)",
    ]

    @Test(arguments: TestServer.postgresFamily, TestServer.postgresFamily)
    func oneScriptGivesTheSameViews(source: TestServer, target: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let manager = ConnectionManager()
        var sessions: [Session] = []
        do {
            for server in [source, target] {
                let session = try await manager.open(ConnectionConfig(
                    driver: .postgres, name: "releases", host: server.host, port: server.port,
                    username: server.username, password: server.password, database: server.database
                ))
                sessions.append(session)
                try await SchemaScriptRun.exec([
                    Self.drop, "CREATE SCHEMA \(Self.schema)", "CREATE TABLE \(Self.schema).orders (id int, total int, code text)",
                    "CREATE TABLE \(Self.schema).\"My orders\" (\"My id\" int)",
                ] + Self.same + Self.different, on: session)
            }
            let run = SchemaScriptRun(
                source: .init(session: sessions[0], schema: Self.schema), target: .init(session: sessions[1], schema: Self.schema), driver: .postgres
            )
            let (one, other) = (try await run.snapshot(run.source), try await run.snapshot(run.target))
            let views = try run.comparison(one, other).entries.filter { $0.source?.rules?.viewText != nil }
            #expect(views.count == Self.same.count + Self.different.count)
            let isOld = [one, other].map { side in
                SpelledText.prefixesColumns(in: side.objects.compactMap { $0.rules?.viewRelease }.first)
            }
            try #require(!isOld.contains(nil))
            let differing = views.filter { $0.outcome != .equal }
            #expect(differing.map(\.id.name).sorted() == (isOld[0] == isOld[1] ? [] : ["counted"]), "\(differing.map(\.rules))")
        } catch {
            Issue.record(error)
        }
        for session in sessions {
            try? await SchemaScriptRun.exec([Self.drop], on: session)
            await manager.close(session.id)
        }
    }
}
