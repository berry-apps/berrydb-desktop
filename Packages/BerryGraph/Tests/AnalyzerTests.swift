import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import Foundation
import Testing

@testable import BerryGraph

/// Deterministic analyzers over the DSG.
@Suite("Schema Analyzer")
struct SchemaAnalyzerTests {
    private func table(_ name: String, in schema: String? = nil, attrs: [String: String] = [:]) -> GraphNode {
        let qualified = schema.map { "\($0).\(name)" } ?? name
        return GraphNode(id: "tbl:\(qualified)", kind: .table, name: name, database: schema, attrs: attrs)
    }

    private func column(_ table: String, _ name: String, pk: Bool = false, nullable: Bool = true) -> GraphNode {
        GraphNode(id: "col:\(table).\(name)", kind: .column, name: name,
                  attrs: ["primaryKey": String(pk), "nullable": String(nullable), "type": "int"])
    }

    private func withColumns(_ table: GraphNode, _ cols: [GraphNode], into graph: inout SchemaGraph) {
        graph.addNode(table)
        for col in cols {
            graph.addNode(col)
            graph.addEdge(GraphEdge(src: table.id, dst: col.id, kind: .hasColumn))
        }
    }

    private func ids(_ insights: [Insight]) -> Set<String> { Set(insights.map(\.id)) }

    @Test func flagsCircularDependency() {
        var g = SchemaGraph()
        g.addNode(table("a"))
        g.addNode(table("b"))
        g.addEdge(GraphEdge(src: "tbl:a", dst: "tbl:b", kind: .references))
        g.addEdge(GraphEdge(src: "tbl:b", dst: "tbl:a", kind: .references))
        let cycle = SchemaAnalyzer.analyze(g).first { $0.id.hasPrefix("schema.cycle") }
        #expect(cycle?.severity == .warning)
        #expect(cycle?.detail.contains("a → b") == true)
    }

    /// The keys are in the model of a snapshot and not in the details of its
    /// tables, so the graph has to come from the model.
    @Test func findsTheCircleOfASnapshotAndSearchesNoHiddenKeyUnasked() {
        let id = Compared.column("id", key: true)
        let snapshot = Compared.snapshot(.postgres, [
            Compared.table("orders", [id, Compared.column("customer_id")], rules: TableRules(foreignKeys: [Compared.key(to: "customers")])),
            Compared.table("customers", [id, Compared.column("last_order_id")], rules: TableRules(foreignKeys: [
                Compared.key("customers_last_order_fkey", ["last_order_id"], to: "orders"),
            ])),
            Compared.table("invoices", [id, Compared.column("order_id")]),
        ])
        let graph = SchemaGraphBuilder.build(GraphReader.StoredDiagram(of: snapshot).model)
        let circle = "schema.cycle.public.customers-public.orders"
        #expect(SchemaAnalyzer.analyze(graph, findsHiddenKeys: false).map(\.id) == [circle])
        #expect(ids(SchemaAnalyzer.analyze(graph)) == [circle, "schema.hidden_fk.public.invoices.order_id"])
    }

    @Test func flagsTableWithoutPrimaryKey() {
        var g = SchemaGraph()
        withColumns(table("logs"), [column("logs", "msg"), column("logs", "at")], into: &g)
        withColumns(table("users"), [column("users", "id", pk: true, nullable: false)], into: &g)
        let insights = SchemaAnalyzer.analyze(g)
        #expect(ids(insights).contains("schema.missing_pk.logs"))
        #expect(!ids(insights).contains("schema.missing_pk.users"))
    }

    @Test func tablesOfOneNameInTwoSchemasAreTwoFindings() {
        var g = SchemaGraph()
        for schema in ["shop", "archive"] {
            withColumns(table("logs", in: schema), [column("\(schema).logs", "msg")], into: &g)
        }
        let insights = SchemaAnalyzer.analyze(g)
        #expect(insights.count == 2)
        #expect(ids(insights) == ["schema.missing_pk.archive.logs", "schema.missing_pk.shop.logs"])
        #expect(insights.allSatisfy { $0.formerID == "schema.missing_pk.logs" })
        #expect(Set(insights.map(\.targetSchema)) == ["archive", "shop"])
    }

    /// The tables of a cycle need not be in one schema.
    @Test func aCycleNamesTheSchemaOfEachTable() {
        var g = SchemaGraph()
        g.addNode(table("b", in: "shop"))
        g.addNode(table("a", in: "crm"))
        g.addEdge(GraphEdge(src: "tbl:shop.b", dst: "tbl:crm.a", kind: .references))
        g.addEdge(GraphEdge(src: "tbl:crm.a", dst: "tbl:shop.b", kind: .references))
        let insights = SchemaAnalyzer.analyze(g)
        #expect(insights.map(\.id) == ["schema.cycle.crm.a-shop.b"])
        #expect(insights.map(\.formerID) == ["schema.cycle.a-b"])
    }

    @Test func flagsHiddenForeignKeyWhenParentExists() {
        var g = SchemaGraph()
        withColumns(table("orders"), [
            column("orders", "id", pk: true, nullable: false),
            column("orders", "customer_id"),
        ], into: &g)
        withColumns(table("customers"), [column("customers", "id", pk: true, nullable: false)], into: &g)
        #expect(ids(SchemaAnalyzer.analyze(g)).contains("schema.hidden_fk.orders.customer_id"))
    }

    @Test func skipsHiddenForeignKeyWhenConstrainedOrNoParent() {
        var g = SchemaGraph()
        withColumns(table("orders"), [column("orders", "customer_id"), column("orders", "widget_id")], into: &g)
        withColumns(table("customers"), [column("customers", "id", pk: true, nullable: false)], into: &g)
        // orders.customer_id is already an enforced FK → not flagged.
        g.addEdge(GraphEdge(src: "tbl:orders", dst: "tbl:customers", kind: .references,
                            pairs: [ColumnPair(column: "customer_id", referencedColumn: "id")]))
        let flagged = ids(SchemaAnalyzer.analyze(g))
        #expect(!flagged.contains("schema.hidden_fk.orders.customer_id"))
        // widget_id has no matching parent table → not flagged either.
        #expect(!flagged.contains("schema.hidden_fk.orders.widget_id"))
    }

    /// What a diagram draws as likely, Insights reports, and nothing else.
    @Test func hiddenForeignKeysFollowTheRuleOfTheDiagram() {
        var g = SchemaGraph()
        func text(_ table: String, _ name: String) -> GraphNode {
            GraphNode(id: "col:\(table).\(name)", kind: .column, name: name, attrs: ["primaryKey": "false", "type": "text"])
        }
        withColumns(table("categories"), [column("categories", "id", pk: true)], into: &g)
        withColumns(table("addresses"), [column("addresses", "id", pk: true)], into: &g)
        withColumns(table("products"), [
            column("products", "id", pk: true), column("products", "category_id"), column("products", "billing_address_id"),
            text("products", "address_id"),
        ], into: &g)
        let found = SchemaAnalyzer.analyze(g).filter { $0.id.contains("hidden_fk") }
        #expect(found.allSatisfy { $0.targetNode == "tbl:products" })
        #expect(found.count == 2 && ids(found) == ["schema.hidden_fk.products.category_id", "schema.hidden_fk.products.billing_address_id"])
    }

    /// `hiddenForeignKeys` once checked "already constrained?" with a scan of
    /// every edge per `_id` column, O(tables × edges), where every sibling
    /// rule goes through `SchemaGraph`'s adjacency maps. The test compares
    /// the cost of a graph 16 times larger against a small one. The work
    /// grows as n log n, from sorting the tables by name. In debug builds on
    /// an M1 Pro, with and without other load, the indexed version measured
    /// 16 to 20× and the edge scan, restored for comparison, 194 to 208×.
    /// Cheaper scans per `_id` column, over the edge kinds or the table
    /// names, measured 125 to 175×. The bound of 64 is about 3× above the
    /// indexed version and 2× below the cheapest of these scans.
    ///
    /// The cost is the CPU time of the test's own thread, not elapsed time.
    /// Elapsed time also counts the time the thread waits for a core: with
    /// other processes competing for the cores, the elapsed ratio of the
    /// indexed version reached 65×, while its CPU time ratio stayed below
    /// 20×. A fixed elapsed-time bound failed under parallel test load too
    /// (8.6 s against a 2 s limit, where the test took 0.12 s alone). The
    /// test function is synchronous, so each analysis runs on the thread
    /// whose clock is read. The sizes alternate over five rounds and the
    /// cheapest run of each counts, so a burst of cache or memory pressure
    /// has to last through all five runs of one size to move the ratio.
    @Test func hiddenForeignKeysScalesLinearlyWithTheGraph() {
        let small = graph(ofTables: 250)
        let large = graph(ofTables: 4000)
        var cheapest = (small: Double.infinity, large: Double.infinity)
        for _ in 0..<5 {
            cheapest.small = min(cheapest.small, analysisCPUTime(small))
            cheapest.large = min(cheapest.large, analysisCPUTime(large))
        }
        let ratio = cheapest.large / cheapest.small
        #expect(ratio < 64, "16× the tables took \(ratio)× the CPU time")
    }

    /// A graph of `n` tables, each with one unconstrained `_id` column and
    /// one unrelated reference to a table of its own (2n tables in all), so
    /// the edge count grows with the table count.
    private func graph(ofTables n: Int) -> SchemaGraph {
        var g = SchemaGraph()
        for i in 0..<n {
            g.addNode(GraphNode(id: "tbl:t\(i)", kind: .table, name: "t\(i)"))
            let col = GraphNode(id: "col:t\(i).x_id", kind: .column, name: "x_id", attrs: ["type": "int"])
            g.addNode(col)
            g.addEdge(GraphEdge(src: "tbl:t\(i)", dst: col.id, kind: .hasColumn))
            g.addNode(GraphNode(id: "tbl:p\(i)", kind: .table, name: "p\(i)"))
            g.addEdge(GraphEdge(src: "tbl:t\(i)", dst: "tbl:p\(i)", kind: .references, pairs: [ColumnPair(column: "other_id", referencedColumn: "id")]))
        }
        return g
    }

    /// Nanoseconds of CPU time the calling thread spent analysing `g`.
    private func analysisCPUTime(_ g: SchemaGraph) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        _ = SchemaAnalyzer.analyze(g)
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
    }

    @Test func flagsAllNullableTable() {
        var g = SchemaGraph()
        withColumns(table("notes"), [column("notes", "a"), column("notes", "b")], into: &g)
        #expect(ids(SchemaAnalyzer.analyze(g)).contains("schema.all_nullable.notes"))
    }
}

@Suite("Index Advisor")
struct IndexAdvisorTests {
    private let postgres: any SQLDialect = PostgresDriver.dialect

    private func index(_ name: String, table: String, unused: Bool, unique: Bool) -> (GraphNode, GraphEdge) {
        let node = GraphNode(id: "idx:\(name)", kind: .index, name: name,
                             attrs: (unused ? Self.watched(days: 30) : IndexUse(scans: 9)).attributes
                                .merging(["unique": String(unique)]) { $1 })
        return (node, GraphEdge(src: "tbl:\(table)", dst: "idx:\(name)", kind: .hasIndex))
    }

    private func base(_ table: GraphNode, _ index: (GraphNode, GraphEdge)) -> SchemaGraph {
        var g = SchemaGraph()
        g.addNode(table)
        g.addNode(index.0)
        g.addEdge(index.1)
        return g
    }

    /// Noon of 1 December 2026 on this Mac, by whose calendar the findings
    /// name a day.
    private static let first = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 12)) ?? .distantPast

    /// No scan in the readings of so many days, on a server that counts since
    /// 1 December.
    private static func watched(days: Int, wasReset: Bool = true, isOnStandby: Bool = false) -> IndexUse {
        IndexUse(
            scans: 0, countsSince: first, wasReset: wasReset, watchedSince: first + 2 * 86_400,
            watchedUntil: first + TimeInterval(2 + days) * 86_400, isOnStandby: isOnStandby
        )
    }

    /// The findings about `name`, an index of the table `Orders` over
    /// `columns` that was never scanned, where the table has a foreign key
    /// over each of `keys`.
    private func unused(
        _ columns: [String], keys: [[String]] = [], name: String = "Orders_idx", schema: String = "Sales",
        use: IndexUse = IndexAdvisorTests.watched(days: 30), dialect: (any SQLDialect)?
    ) -> [Insight] {
        let table = GraphNode(id: "tbl:Orders", kind: .table, name: "Orders", database: schema)
        let index = GraphNode(
            id: "idx:Orders_idx", kind: .index, name: name, database: schema,
            attrs: use.attributes.merging(["unique": "false", "columns": columns.joined(separator: ",")]) { $1 }
        )
        var g = base(table, (index, GraphEdge(src: table.id, dst: index.id, kind: .hasIndex)))
        for key in keys {
            g.addEdge(GraphEdge(
                src: table.id, dst: "tbl:parent", kind: .references, pairs: key.map { ColumnPair(column: $0, referencedColumn: "id") }
            ))
        }
        return IndexAdvisor.analyze(g, dialect: dialect)
    }

    @Test func anUnusedIndexIsDroppedByItsQualifiedName() throws {
        let insight = try #require(unused(["note"], dialect: postgres).first)
        #expect(insight.id == "index.unused.Sales.Orders_idx" && insight.severity == .warning)
        #expect(insight.suggestedSQL == #"DROP INDEX "Sales"."Orders_idx";"#)
    }

    @Test func unusedIndexSaysSinceWhen() throws {
        func detail(_ use: IndexUse) throws -> String {
            let insight = try #require(unused(["note"], use: use, dialect: postgres).first)
            #expect(insight.id == "index.unused.Sales.Orders_idx")
            #expect(insight.detail.contains("a job at the end of a month or a year"))
            #expect(insight.detail.contains("this server"))
            return insight.detail
        }
        let first = Self.first, third = first + 2 * 86_400
        let counted = "Orders_idx on Orders has 0 scans on this server since the counters "
        #expect(try detail(IndexUse(scans: 0, countsSince: first, wasReset: true))
            .hasPrefix(counted + "were reset on 1 Dec 2026 (the index may be newer). "))
        #expect(try detail(IndexUse(scans: 0, countsSince: first)).hasPrefix(counted + "began on 1 Dec 2026 (the index may be newer). "))
        #expect(try detail(Self.watched(days: 30)).contains("(the index may be newer), and in every reading since 3 Dec 2026. "))
        #expect(try !detail(IndexUse(scans: 0, countsSince: first, watchedSince: first, watchedUntil: third)).contains("every reading"))
        #expect(try detail(IndexUse(scans: 0, watchedSince: third, watchedUntil: third))
            .hasPrefix("Orders_idx on Orders has 0 scans on this server in every reading since 3 Dec 2026. "))
        #expect(try detail(IndexUse(scans: 0)).contains("BerryDB does not know since when"))
        #expect(try detail(Self.watched(days: 30)).contains("queries on a standby, whose scans this server does not count"))
    }

    /// The day after a crash every index has no scan.
    @Test func anIndexIsDroppedOnlyAfterThirtyDaysInOnePeriod() throws {
        let first = Self.first
        let uses = [
            IndexUse(scans: 0), IndexUse(scans: 0, countsSince: first, wasReset: true), Self.watched(days: 29),
            // The server no longer says whether it was one period.
            IndexUse(scans: 0, watchedSince: first, watchedUntil: first + 90 * 86_400),
        ]
        for use in uses {
            let insight = try #require(unused(["note"], use: use, dialect: postgres).first)
            #expect(insight.severity == .info && insight.suggestedSQL == nil && insight.id == "index.unused.Sales.Orders_idx")
            #expect(insight.title == "No scans counted yet: Orders_idx" && insight.detail.contains("only after 30 days"))
        }
        let insight = try #require(unused(["note"], use: Self.watched(days: 30), dialect: postgres).first)
        #expect(insight.severity == .warning && insight.title == "Unused index Orders_idx" && insight.suggestedSQL != nil)
        #expect(!insight.detail.contains("only after 30 days"))
        #expect(unused(["note"], use: IndexUse(scans: 0, isCounted: false), dialect: postgres).isEmpty)
        #expect(unused(["note"], use: IndexUse(scans: 1, countsSince: first), dialect: postgres).isEmpty)
    }

    @Test func onAStandbyThePrimaryCountsElsewhere() throws {
        let insight = try #require(unused(["note"], use: Self.watched(days: 30, isOnStandby: true), dialect: postgres).first)
        #expect(insight.detail.contains("queries on the primary, whose scans this standby does not count"))
        #expect(insight.suggestedSQL == nil && insight.severity == .info)
        #expect(insight.title == "No scans counted on this standby: Orders_idx" && !insight.detail.contains("only after 30 days"))
    }

    @Test func theSuggestedStatementIsAboutThatIndexAlone() throws {
        let insight = try #require(unused(["note"], name: #"a"b.c;d"#, schema: #"x";y.z"#, dialect: postgres).first)
        let sql = try #require(insight.suggestedSQL)
        #expect(sql == #"DROP INDEX "x"";y.z"."a""b.c;d";"#)
        #expect(DangerGuard.classify(sql, driver: .postgres).map(\.effect) == [.schemaDrop(.drop)])
    }

    /// A dialect that cannot name the index by its schema alone writes none.
    @Test func anUnusedIndexWithoutAStatementIsStillReported() {
        #expect(unused(["note"], dialect: MySQLDriver.dialect).map(\.suggestedSQL) == [nil])
        #expect(unused(["note"], dialect: nil).map(\.suggestedSQL) == [nil])
        let g = base(GraphNode(id: "tbl:t", kind: .table, name: "t"),
                     index("dead_idx", table: "t", unused: true, unique: false))
        let bare = IndexAdvisor.analyze(g, dialect: postgres)
        #expect(bare.map(\.id) == ["index.unused.dead_idx"] && bare.map(\.suggestedSQL) == [nil])
    }

    @Test func anIndexThatServesAForeignKeyIsNotUnused() {
        #expect(unused(["customer_id"], keys: [["customer_id"]], dialect: postgres).isEmpty)
        #expect(unused(["b", "a", "note"], keys: [["note"], ["a", "b"]], dialect: postgres).isEmpty)
        #expect(unused(["a,b"], keys: [["a,b"]], dialect: postgres).isEmpty)
        // The key is not at the start, or the index has only a part of it.
        #expect(unused(["note", "customer_id"], keys: [["customer_id"]], dialect: postgres).count == 1)
        #expect(unused(["a"], keys: [["a", "b"]], dialect: postgres).count == 1)
        // A key whose columns are not known says nothing about the index.
        #expect(unused(["note"], keys: [[]], dialect: postgres).count == 1)
    }

    @Test func skipsUnusedUniqueIndex() {
        let g = base(GraphNode(id: "tbl:t", kind: .table, name: "t"),
                     index("t_pkey", table: "t", unused: true, unique: true))
        #expect(IndexAdvisor.analyze(g, dialect: postgres).isEmpty)
    }

    @Test func flagsSequentialScanHeavyTable() {
        var g = SchemaGraph()
        g.addNode(GraphNode(id: "tbl:big", kind: .table, name: "big",
                            attrs: ["seq_scan": "200", "idx_scan": "1", "rows": "5000"]))
        g.addNode(GraphNode(id: "tbl:small", kind: .table, name: "small",
                            attrs: ["seq_scan": "5", "idx_scan": "0", "rows": "10"]))
        let flagged = Set(IndexAdvisor.analyze(g, dialect: postgres).map(\.id))
        #expect(flagged.contains("index.seq_scan.big"))
        #expect(!flagged.contains("index.seq_scan.small"))
    }
}

@Suite("Ids of findings")
struct InsightIDTests {
    /// What every rule but the one about foreign keys without an index finds
    /// in one schema.
    private func findings(in schema: String?) throws -> [Insight] {
        func ref(_ name: String) -> TableRef { TableRef(database: schema, name: name) }
        func column(_ name: String, key: Bool = false) -> ColumnInfo {
            ColumnInfo(name: name, declaredType: "int", isNullable: !key, defaultValue: nil, isPrimaryKey: key)
        }
        func index(_ name: String, _ column: String) -> IndexInfo { IndexInfo(name: name, isUnique: false, columns: [column]) }
        let details = [
            TableDetail(
                ref: ref("logs"), columns: [column("msg"), column("at")],
                indexes: [index("idx_logs_msg", "msg"), index("idx_logs_at", "at"), index("old", "msg")], foreignKeys: []
            ),
            TableDetail(ref: ref("customers"), columns: [column("id", key: true)], indexes: [], foreignKeys: []),
            TableDetail(ref: ref("orders"), columns: [column("id", key: true), column("customer_id")], indexes: [], foreignKeys: []),
            TableDetail(
                ref: ref("a"), columns: [column("id", key: true), column("other")], indexes: [],
                foreignKeys: [ForeignKeyInfo(column: "other", referencedTable: "b", referencedColumn: "id")]
            ),
            TableDetail(
                ref: ref("b"), columns: [column("id", key: true), column("other")], indexes: [],
                foreignKeys: [ForeignKeyInfo(column: "other", referencedTable: "a", referencedColumn: "id")]
            ),
        ]
        var graph = SchemaGraphBuilder.build(objects: [], details: Dictionary(uniqueKeysWithValues: details.map { ($0.ref, $0) }))
        var logs = try #require(graph.nodes[GraphID.node(.table, database: schema, name: "logs")])
        logs.attrs = ["seq_scan": "200", "idx_scan": "1", "rows": "5000"]
        graph.addNode(logs)
        var old = try #require(graph.nodes[GraphID.node(.index, database: schema, name: "old", in: "logs")])
        old.attrs.merge(IndexUse(scans: 0).attributes) { $1 }
        graph.addNode(old)
        return InsightEngine.analyze(graph, dialect: .postgres) + ConventionMemory.namingMismatches(graph)
    }

    /// Without a schema the ids are those that earlier versions stored.
    @Test func everyRuleNamesTheSchemaWhereThereIsOne() throws {
        let bare = try findings(in: nil), qualified = try findings(in: "shop")
        #expect(bare.map(\.id).sorted() == [
            "index.seq_scan.logs", "index.unused.old", "schema.all_nullable.logs", "schema.cycle.a-b",
            "schema.hidden_fk.orders.customer_id", "schema.missing_pk.logs", "schema.naming_convention.old",
        ])
        #expect(bare.allSatisfy { $0.formerID == nil })
        #expect(qualified.map(\.id).sorted() == [
            "index.seq_scan.shop.logs", "index.unused.shop.old", "schema.all_nullable.shop.logs", "schema.cycle.shop.a-shop.b",
            "schema.hidden_fk.shop.orders.customer_id", "schema.missing_pk.shop.logs", "schema.naming_convention.shop.old",
        ])
        #expect(qualified.compactMap(\.formerID).sorted() == bare.map(\.id).sorted())
        #expect(qualified.allSatisfy { $0.targetSchema == "shop" })
    }

    @Test func aFindingWithoutAFormerIDIsStillRead() throws {
        let json = #"{"id":"schema.missing_pk.logs","severity":1,"category":"schema","title":"t","detail":"d"}"#
        let insight = try JSONDecoder().decode(Insight.self, from: Data(json.utf8))
        #expect(insight == Insight(id: "schema.missing_pk.logs", severity: .warning, category: .schema, title: "t", detail: "d"))
        #expect(insight.formerID == nil)
    }
}

@Suite("InsightEngine ordering")
struct InsightEngineTests {
    @Test func sortsMostSevereFirst() {
        var g = SchemaGraph()
        // A warning (missing PK) and an info (all-nullable) from the same table.
        g.addNode(GraphNode(id: "tbl:t", kind: .table, name: "t"))
        for name in ["a", "b"] {
            let col = GraphNode(id: "col:t.\(name)", kind: .column, name: name,
                                attrs: ["primaryKey": "false", "nullable": "true", "type": "int"])
            g.addNode(col)
            g.addEdge(GraphEdge(src: "tbl:t", dst: col.id, kind: .hasColumn))
        }
        let insights = InsightEngine.analyze(g, dialect: .postgres)
        #expect(insights.count >= 2)
        #expect(insights.first?.severity == .warning) // missing_pk before all_nullable
    }
}
