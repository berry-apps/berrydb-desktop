import BerryCore
import BerryDriverKit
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
    /// Noon of 1 December 2026 on this Mac, by whose calendar the words name a
    /// day.
    private static let first = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 12)) ?? .distantPast

    @Test func anIndexWithoutScansSaysSinceWhen() {
        let first = Self.first, third = first + 2 * 86_400
        let counted = "0 scans on this server since the counters "
        func words(_ since: Date?, wasReset: Bool = false, watched: Date? = nil, until: Date? = nil) -> String {
            IndexAdvisor.words(for: IndexUse(scans: 0, countsSince: since, wasReset: wasReset, watchedSince: watched, watchedUntil: until))
        }
        #expect(words(first, wasReset: true) == counted + "were reset on 1 Dec 2026 (the index may be newer)")
        #expect(words(first) == counted + "began on 1 Dec 2026 (the index may be newer)")
        #expect(words(first, watched: third, until: third + 86_400).hasSuffix("newer), and in every reading since 3 Dec 2026"))
        #expect(!words(first, watched: first, until: third).contains("every reading"))
        #expect(words(nil, watched: third, until: third) == "0 uses counted on this server in every reading since 3 Dec 2026")
        #expect(words(nil).contains("BerryDB does not know since when"))
    }

    /// Every server counts its own scans alone.
    @Test func theAdviceNamesTheOtherServer() {
        #expect(IndexAdvisor.advice(isOnStandby: false).contains("queries on a standby, whose scans this server does not count"))
        #expect(IndexAdvisor.advice(isOnStandby: true).contains("queries on the primary, whose scans this standby does not count"))
        for isOnStandby in [true, false] {
            #expect(IndexAdvisor.advice(isOnStandby: isOnStandby).contains("a job at the end of a month, a quarter or a year"))
        }
    }

    @Test func anIndexThatServesAForeignKeyIsNotSpare() {
        func isSpare(_ columns: [String], keys: [[String]] = [], isUnique: Bool = false, use: IndexUse = IndexUse(scans: 0)) -> Bool {
            let edges = keys.map { key in
                GraphEdge(src: "a", dst: "b", kind: .references, pairs: key.map { ColumnPair(column: $0, referencedColumn: "id") })
            }
            return IndexAdvisor.isSpare(use, isUnique: isUnique, columns: columns, keys: edges)
        }
        #expect(isSpare(["note"]) && !isSpare(["note"], isUnique: true))
        #expect(!isSpare(["note"], use: IndexUse(scans: 1)) && !isSpare(["note"], use: IndexUse(scans: 0, isCounted: false)))
        #expect(!isSpare(["customer_id"], keys: [["customer_id"]]) && !isSpare(["b", "a", "note"], keys: [["note"], ["a", "b"]]))
        #expect(!isSpare(["a,b"], keys: [["a,b"]]))
        // One of its columns is enough, also behind another one.
        #expect(!isSpare(["a"], keys: [["a", "b"]]) && !isSpare(["note", "customer_id"], keys: [["customer_id"]]))
        // A key whose columns are not known says nothing about the index.
        #expect(isSpare(["note"], keys: [[]]))
    }
}

@Suite("Ids of findings")
struct InsightIDTests {
    /// What every rule finds in one schema.
    private func findings(in schema: String?) -> [Insight] {
        func ref(_ name: String) -> TableRef { TableRef(database: schema, name: name) }
        func column(_ name: String, key: Bool = false) -> ColumnInfo {
            ColumnInfo(name: name, declaredType: "int", isNullable: !key, defaultValue: nil, isPrimaryKey: key)
        }
        let details = [
            TableDetail(ref: ref("logs"), columns: [column("msg"), column("at")], indexes: [], foreignKeys: []),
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
        let graph = SchemaGraphBuilder.build(objects: [], details: Dictionary(uniqueKeysWithValues: details.map { ($0.ref, $0) }))
        return InsightEngine.analyze(graph, dialect: .postgres)
    }

    /// Without a schema the ids are those that earlier versions stored.
    @Test func everyRuleNamesTheSchemaWhereThereIsOne() {
        let bare = findings(in: nil), qualified = findings(in: "shop")
        #expect(bare.map(\.id).sorted() == [
            "schema.all_nullable.logs", "schema.cycle.a-b", "schema.hidden_fk.orders.customer_id", "schema.missing_pk.logs",
        ])
        #expect(qualified.map(\.id).sorted() == [
            "schema.all_nullable.shop.logs", "schema.cycle.shop.a-shop.b", "schema.hidden_fk.shop.orders.customer_id",
            "schema.missing_pk.shop.logs",
        ])
        #expect(qualified.allSatisfy { $0.targetSchema == "shop" })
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
