import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import Testing

@testable import BerryAI

/// `graph_query` over the stored schema — metadata only, entirely local (no
/// DBMS). Uses an in-memory store seeded with a small FK graph: order_items →
/// orders → customers, order_items → products, payments → orders, and a view
/// order_summary, which the stored schema relates to no table.
@MainActor
@Suite("GraphToolExecutor")
struct GraphToolExecutorTests {
    private let profile = UUID()

    private final class SnapshotSequence: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshots: [SchemaGraph]
        private var storedLoadCount = 0

        var loadCount: Int {
            lock.withLock { storedLoadCount }
        }

        init(_ snapshots: [SchemaGraph]) {
            self.snapshots = snapshots
        }

        func load(_: UUID) -> SchemaGraph {
            lock.withLock {
                storedLoadCount += 1
                return snapshots[min(storedLoadCount - 1, snapshots.count - 1)]
            }
        }
    }

    /// A reader over a store holding `objects` and `relations` the way a
    /// harvest pass lists them, with `stats` as the latest statistics.
    private func reader(
        _ objects: [SchemaListedObject], _ relations: [SchemaListedRelation] = [], stats: [SchemaStatsRecord] = []
    ) throws -> GraphReader {
        let store = try BerryStore(path: ":memory:")
        _ = try store.applySchemaListing(
            profileID: profile, objects: objects, relations: relations, now: Date(timeIntervalSince1970: 1000)
        )
        try store.replaceSchemaStats(profileID: profile, place: nil, rows: stats)
        return GraphReader(store: store)
    }

    private func table(_ name: String, in database: String? = nil) -> SchemaListedObject {
        SchemaListedObject(database: database, name: name, kind: "table", fingerprint: nil)
    }

    /// `source.<target>_id` referencing `target.id`.
    private func reference(_ source: String, _ target: String, in database: String? = nil) -> SchemaListedRelation {
        SchemaListedRelation(
            srcDatabase: database, srcName: source, srcColumn: "\(target)_id",
            dstDatabase: database, dstName: target, dstColumn: "id", constraintName: nil
        )
    }

    private func seededReader() throws -> GraphReader {
        try reader(
            ["customers", "orders", "order_items", "products", "payments"].map { table($0) }
                + [SchemaListedObject(database: nil, name: "order_summary", kind: "view", fingerprint: nil)],
            [
                reference("orders", "customers"), reference("order_items", "orders"),
                reference("order_items", "products"), reference("payments", "orders"),
            ]
        )
    }

    private func decode(_ outcome: ToolOutcome) -> [String: Any] {
        guard let json = outcome.resultJSON,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        else { return [:] }
        return object
    }

    private func call(_ args: [String: String]) -> AIToolCall {
        AIToolCall(id: "c", name: "graph_query", args: args)
    }

    @Test func rulesAreThoseOfTheStore() async throws {
        let store = try BerryStore(path: ":memory:")
        _ = try store.applySchemaListing(
            profileID: profile, objects: [table("orders", in: "shop"), table("items", in: "shop")], relations: [],
            now: Date(timeIntervalSince1970: 1000)
        )
        let detail = SchemaDetailWrite(
            database: "shop", name: "orders", kind: "table", fingerprint: nil, definitionHash: "h",
            definition: #"{"columns":[],"indexes":[]}"#, columnText: "", indexText: ""
        )
        _ = try store.applySchemaDetails(profileID: profile, details: [detail], now: Date(), changeID: nil)
        let json = #"{"columns":[],"constraints":[{"definition":"total > 0","kind":"check"}],"foreign_keys":[],"indexes":[]}"#
        let rules = SchemaRulesRecord(database: "shop", name: "orders", kind: "table", rules: json)
        try store.applySchemaRules(profileID: profile, rules: [rules], scope: nil)
        let executor = GraphToolExecutor(reader: GraphReader(store: store), profileID: profile)
        let read = await executor.execute(call(["op": "rules", "table": "orders"]))
        #expect(read.resultJSON == #"[{"rules":\#(json),"rules_pending":false,"table":"shop.orders"}]"#)
        let pending = await executor.execute(call(["op": "rules", "table": "shop.items"]))
        #expect(pending.resultJSON == #"[{"rules_pending":true,"table":"shop.items"}]"#)
        let missing = decode(await executor.execute(call(["op": "rules", "table": "nothing"])))
        #expect(missing["error"] != nil)
    }

    /// The server did not give the actions of this key, which the Graph
    /// Explorer says too.
    @Test func whatTheServerDidNotGiveOfAKeyIsNamed() async throws {
        let store = try BerryStore(path: ":memory:")
        _ = try store.applySchemaListing(
            profileID: profile, objects: [table("orders", in: "shop")], relations: [], now: Date(timeIntervalSince1970: 1000)
        )
        let detail = SchemaDetailWrite(
            database: "shop", name: "orders", kind: "table", fingerprint: nil, definitionHash: "h",
            definition: #"{"columns":[],"indexes":[]}"#, columnText: "", indexText: ""
        )
        _ = try store.applySchemaDetails(profileID: profile, details: [detail], now: Date(), changeID: nil)
        let json = #"{"columns":[],"constraints":[],"foreign_keys":[{"columns":["a"],"referenced_columns":["id"],"referenced_table":"p"}],"indexes":[]}"#
        let record = SchemaRulesRecord(database: "shop", name: "orders", kind: "table", rules: json)
        try store.applySchemaRules(profileID: profile, rules: [record], scope: nil)
        let executor = GraphToolExecutor(reader: GraphReader(store: store), profileID: profile)
        let read = try #require(await executor.execute(call(["op": "rules", "table": "orders"])).resultJSON)
        #expect(read.contains(#""unknown":["on_delete","on_update"]"#), "\(read)")
    }

    /// A conversation that left values out leaves them out of the rules too.
    @Test func rulesGiveNoValueWhereTheyAreLeftOut() async throws {
        let store = try BerryStore(path: ":memory:")
        _ = try store.applySchemaListing(
            profileID: profile, objects: [table("orders", in: "shop")], relations: [], now: Date(timeIntervalSince1970: 1000)
        )
        let detail = SchemaDetailWrite(
            database: "shop", name: "orders", kind: "table", fingerprint: nil, definitionHash: "h",
            definition: #"{"columns":[],"indexes":[]}"#, columnText: "", indexText: ""
        )
        _ = try store.applySchemaDetails(profileID: profile, details: [detail], now: Date(), changeID: nil)
        var rules = TableRules(viewText: "SELECT 'secretq'")
        rules.comment = "zqbob made it"
        rules.constraints = [.init(name: "vip", kind: .check, definition: "note <> 'secretq'")]
        rules.columns = [.init(name: "note"), .init(name: "source")]
        rules.columns[1].comment = "password=hunter2"
        rules.columns[1].exactType = "nvarchar(50)"
        rules.columns[0].expression = "concat('secretq')"
        rules.columns[0].comment = "zqann asked for it"
        rules.indexes = [.init(name: "part", method: nil, isUnique: false, parts: [.init("(note = 'secretq')", isExpression: true)])]
        rules.indexes.append(.init(name: "zqindex", method: nil, isUnique: false, parts: [.init("note")]))
        rules.indexes[1].properties = ["COMMENT 'the password is hunter3'"]
        rules.indexes[0].filter = "note = 'secretq'"
        rules.indexes[0].properties = ["COMMENT 'secretq'"]
        let record = SchemaRulesRecord(database: "shop", name: "orders", kind: "table", rules: try rules.json())
        try store.applySchemaRules(profileID: profile, rules: [record], scope: nil)
        let executor = GraphToolExecutor(reader: GraphReader(store: store), profileID: profile)
        let open = try #require(await executor.execute(call(["op": "rules", "table": "orders"])).resultJSON)
        #expect(open.contains("zqann asked for it") && open.contains("zqbob made it"))
        #expect(!open.contains("hunter") && open.contains("(kept back)"), "\(open)")
        #expect(open.contains("zqindex") && open.contains(#""exact_type":"nvarchar(50)""#), "\(open)")

        executor.withoutValues = { _ in "'VALUE_1'" }
        let kept = try #require(await executor.execute(call(["op": "rules", "table": "orders"])).resultJSON)
        #expect(!kept.contains("secretq") && !kept.contains("zqann") && !kept.contains("zqbob") && kept.contains("VALUE_1") && kept.contains("vip"), "\(kept)")
    }

    /// The tool declares its argument as `table`.
    @Test func theOtherOperationsTakeTheDeclaredArgument() async throws {
        let executor = GraphToolExecutor(reader: try seededReader(), profileID: profile)
        let result = decode(await executor.execute(call(["op": "neighbors", "table": "orders"])))
        #expect(result["depends_on"] as? [String] == ["customers"])
    }

    @Test func blastRadiusListsEverythingThatDependsOnATable() async throws {
        let executor = GraphToolExecutor(reader: try seededReader(), profileID: profile)
        let outcome = await executor.execute(call(["op": "blast_radius", "node": "customers"]))
        #expect(outcome.status == "ok")
        let impacted = Set(decode(outcome)["impacted"] as? [String] ?? [])
        // orders (FK), order_items and payments (transitive FKs).
        #expect(impacted == ["orders", "order_items", "payments"])
        #expect(decode(outcome)["count"] as? Int == 3)
    }

    @Test func pathReturnsTheDependencyChain() async throws {
        let executor = GraphToolExecutor(reader: try seededReader(), profileID: profile)
        let outcome = await executor.execute(call(["op": "path", "from": "order_items", "to": "customers"]))
        #expect(decode(outcome)["reachable"] as? Bool == true)
        #expect(decode(outcome)["path"] as? [String] == ["order_items", "orders", "customers"])
    }

    @Test func pathReportsUnreachable() async throws {
        let executor = GraphToolExecutor(reader: try seededReader(), profileID: profile)
        // customers depends on nothing → cannot reach products following FKs out.
        let outcome = await executor.execute(call(["op": "path", "from": "customers", "to": "products"]))
        #expect(decode(outcome)["reachable"] as? Bool == false)
        #expect((decode(outcome)["path"] as? [String])?.isEmpty == true)
    }

    @Test func neighborsSplitsDependenciesByDirection() async throws {
        let executor = GraphToolExecutor(reader: try seededReader(), profileID: profile)
        let outcome = await executor.execute(call(["op": "neighbors", "node": "orders"]))
        #expect(decode(outcome)["depends_on"] as? [String] == ["customers"])
        #expect(decode(outcome)["depended_on_by"] as? [String] == ["order_items", "payments"])
    }

    @Test func topCentralityRanksMostDependedUpon() async throws {
        let executor = GraphToolExecutor(reader: try seededReader(), profileID: profile)
        let outcome = await executor.execute(call(["op": "top_centrality", "k": "2"]))
        let top = decode(outcome)["top_by_dependents"] as? [[String: Any]] ?? []
        #expect(top.count == 2)
        // orders has 2 dependents (order_items + payments) — the top.
        #expect(top.first?["node"] as? String == "orders")
        #expect(top.first?["in_degree"] as? Int == 2)
    }

    @Test func sccReportsNoCyclesForAcyclicSchema() async throws {
        let executor = GraphToolExecutor(reader: try seededReader(), profileID: profile)
        let outcome = await executor.execute(call(["op": "scc"]))
        #expect(decode(outcome)["has_cycles"] as? Bool == false)
        #expect((decode(outcome)["circular_dependencies"] as? [[String]])?.isEmpty == true)
    }

    @Test func sccDetectsACircularDependency() async throws {
        let cyclic = try reader([table("a"), table("b")], [reference("a", "b"), reference("b", "a")])
        let executor = GraphToolExecutor(reader: cyclic, profileID: profile)
        let outcome = await executor.execute(call(["op": "scc"]))
        #expect(decode(outcome)["has_cycles"] as? Bool == true)
        let cycles = decode(outcome)["circular_dependencies"] as? [[String]] ?? []
        #expect(cycles.first.map(Set.init) == ["a", "b"])
    }

    @Test func unknownNodeReturnsErrorWithAvailableNames() async throws {
        let executor = GraphToolExecutor(reader: try seededReader(), profileID: profile)
        let outcome = await executor.execute(call(["op": "blast_radius", "node": "nope"]))
        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("customers") == true)
    }

    @Test func duplicateUnqualifiedNamePreservesLegacyExecutorSelection() async throws {
        let duplicated = try reader(
            [
                table("orders", in: "alpha"), table("orders", in: "beta"),
                table("alpha_customer", in: "alpha"), table("beta_customer", in: "beta"),
            ],
            [reference("orders", "alpha_customer", in: "alpha"), reference("orders", "beta_customer", in: "beta")]
        )
        let executor = GraphToolExecutor(reader: duplicated, profileID: profile)
        let outcome = await executor.execute(call(["op": "neighbors", "node": "orders"]))

        #expect(outcome.status == "ok")
        // Legacy accepted the duplicate and selected one match. Pin that
        // compatibility to the smallest stable id instead of Dictionary order.
        #expect(decode(outcome)["depends_on"] as? [String] == ["alpha_customer"])
    }

    @Test func pathResolvesBothLegacyReferencesFromOneSnapshot() async throws {
        var first = SchemaGraph()
        first.addNode(GraphNode(id: "tbl:a:source", kind: .table, name: "source", database: "a"))
        first.addNode(GraphNode(id: "tbl:b:source", kind: .table, name: "source", database: "b"))
        first.addNode(GraphNode(id: "tbl:a:target", kind: .table, name: "target", database: "a"))
        first.addNode(GraphNode(id: "tbl:b:target", kind: .table, name: "target", database: "b"))
        first.addEdge(GraphEdge(src: "tbl:a:source", dst: "tbl:a:target", kind: .references))

        // A second load would observe a deliberately incompatible snapshot.
        // This makes the test prove both references are resolved atomically
        // from the one graph loaded for the operation, not merely count calls.
        var second = SchemaGraph()
        second.addNode(GraphNode(id: "tbl:z:source", kind: .table, name: "source", database: "z"))
        second.addNode(GraphNode(id: "tbl:z:target", kind: .table, name: "target", database: "z"))

        let source = SnapshotSequence([first, second])
        let service = BerryGraphQueryService(loadGraph: source.load)
        let executor = GraphToolExecutor(service: service, profileID: profile)
        let outcome = await executor.execute(call(["op": "path", "from": "source", "to": "target"]))

        #expect(outcome.status == "ok")
        #expect(decode(outcome)["reachable"] as? Bool == true)
        #expect(decode(outcome)["path"] as? [String] == ["source", "target"])
        #expect(source.loadCount == 1)
    }

    /// Each operation reads the stored schema and walks a graph built from
    /// it, which for a large schema is slow enough to stall the UI.
    @Test func graphOperationsReadTheSchemaOffTheMainThread() async throws {
        let threads = ThreadLog()
        let service = BerryGraphQueryService(loadGraph: { _ in
            threads.record(Thread.isMainThread)
            var graph = SchemaGraph()
            graph.addNode(GraphNode(id: "tbl:shop:orders", kind: .table, name: "orders", database: "shop"))
            return graph
        })
        let executor = GraphToolExecutor(service: service, profileID: profile)

        let outcome = await executor.execute(call(["op": "scc"]))

        #expect(outcome.status == "ok")
        #expect(threads.onMain == [false])
    }

    @Test func unknownOpIsRejected() async throws {
        let executor = GraphToolExecutor(reader: try seededReader(), profileID: profile)
        let outcome = await executor.execute(call(["op": "louvain"]))
        #expect(outcome.status == "error")
    }

    @Test func nonGraphToolIsNotHandled() async throws {
        let executor = GraphToolExecutor(reader: try seededReader(), profileID: profile)
        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_sql", args: [:]))
        #expect(outcome.status == "error")
    }

    @Test func emptyGraphReportsNothingHarvested() async throws {
        let executor = GraphToolExecutor(reader: GraphReader(store: try BerryStore(path: ":memory:")), profileID: UUID())
        let outcome = await executor.execute(call(["op": "scc"]))
        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("harvested") == true)
    }

    @Test func emptyGraphStillPrecedesUnknownOperationValidation() async throws {
        let executor = GraphToolExecutor(reader: GraphReader(store: try BerryStore(path: ":memory:")), profileID: UUID())
        let outcome = await executor.execute(call(["op": "louvain"]))
        #expect(outcome.status == "error")
        #expect(decode(outcome)["error"] as? String ==
            "No schema graph has been harvested yet for this connection.")
    }

 // MARK: - get_stats

    /// `orders` with its counters, a key and an index, neither scanned in two
    /// readings of 35 days.
    private func statsReader(health: SchemaTableHealth? = nil) throws -> GraphReader {
        let store = try BerryStore(path: ":memory:")
        let connection = ConnectionProfile(id: profile, driverID: "postgres", name: "Shop", host: "db.example.com", database: "shop")
        try store.save(connection)
        let listing = try store.applySchemaListing(
            profileID: profile, objects: [table("orders")], relations: [], now: Date(timeIntervalSince1970: 1000)
        )
        let definition = SchemaDefinition(columns: [], indexes: [
            .init(name: "orders_pk", unique: true, columns: ["id"]), .init(name: "orders_dead_idx", unique: false, columns: ["note"]),
        ])
        _ = try store.applySchemaDetails(profileID: profile, details: [SchemaDetailWrite(
            database: nil, name: "orders", kind: "table", fingerprint: nil, definitionHash: definition.hash,
            definition: try definition.json(), columnText: definition.columnText, indexText: definition.indexText
        )], now: Date(timeIntervalSince1970: 1000), changeID: listing.changeID)
        for time in [1_790_000_000, 1_790_000_000 + 35 * 86_400].map(Date.init(timeIntervalSince1970:)) {
            try store.replaceSchemaStats(
                profileID: profile, place: connection.placeFingerprint(database: "shop"), rows: [SchemaStatsRecord(
                    profileID: profile, database: nil, name: "orders", rows: 1000, sizeBytes: 40960, indexStats: #"""
                        {"orders_pk":{"countsSince":1789000000,"idxScan":0,"oid":1},
                        "orders_dead_idx":{"countsSince":1789000000,"idxScan":0,"oid":2}}
                        """#, updatedAt: time, health: health
                )], countedAt: time
            )
        }
        return GraphReader(store: store)
    }

    @Test func getStatsSummaryListsTablesAndUnusedIndexes() async throws {
        let executor = GraphToolExecutor(reader: try statsReader(), profileID: profile)
        let outcome = await executor.execute(AIToolCall(id: "c", name: "get_stats", args: [:]))
        #expect(outcome.status == "ok")
        let tables = decode(outcome)["tables"] as? [[String: Any]] ?? []
        #expect(tables.first?["name"] as? String == "orders")
        #expect(tables.first?["rows"] as? String == "1000")
        #expect(decode(outcome)["unused_indexes"] as? [String] == ["orders_dead_idx"])
        let withoutScans = decode(outcome)["indexes_without_scans"] as? [[String: Any]] ?? []
        #expect(withoutScans.map { $0["name"] as? String } == ["orders_dead_idx"] && withoutScans.first?["unused"] as? Bool == true)
        #expect((withoutScans.first?["scans"] as? String)?.hasPrefix("0 scans on this server since the counters began on ") == true)
        #expect((decode(outcome)["index_note"] as? String)?.contains("queries on a standby") == true)
    }

    @Test func getStatsForTableIncludesItsIndexes() async throws {
        let executor = GraphToolExecutor(reader: try statsReader(), profileID: profile)
        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_stats", args: ["table": "orders"])
        )
        #expect(outcome.status == "ok")
        #expect(decode(outcome)["table"] as? String == "orders")
        #expect(decode(outcome)["size_bytes"] as? String == "40960")
        let indexes = decode(outcome)["indexes"] as? [[String: Any]] ?? []
        #expect(indexes.contains {
            ($0["name"] as? String) == "orders_dead_idx" && ($0["unused"] as? String) == "true"
        })
        #expect(indexes.contains { ($0["name"] as? String) == "orders_pk" && $0["unused"] == nil })
        #expect(decode(outcome)["index_note"] != nil)
    }

    /// The last reading got no size, so the store kept that of an earlier day.
    @Test func aSizeOfAnEarlierReadingHasItsDate() async throws {
        for (time, date) in [(1_790_000_000, "2026-09-21T14:13:20Z"), (nil, nil)] as [(Int64?, String?)] {
            let reader = try statsReader(health: SchemaTableHealth(deadRows: 5, sizeReadAt: time))
            let executor = GraphToolExecutor(reader: reader, profileID: profile)
            let one = decode(await executor.execute(AIToolCall(id: "c", name: "get_stats", args: ["table": "orders"])))
            #expect(one["size_bytes"] as? String == "40960" && one["size_read_at"] as? String == date)
            let all = decode(await executor.execute(AIToolCall(id: "c", name: "get_stats", args: [:])))
            let table = (all["tables"] as? [[String: Any]])?.first
            #expect(table?["size_bytes"] as? String == "40960" && table?["size_read_at"] as? String == date)
        }
    }
}

/// The `ToolRouter` dispatches by tool name across executors.
@MainActor
@Suite("ToolRouter")
struct ToolRouterTests {
    private final class StubExecutor: AIToolExecutor {
        let tag: String
        init(_ tag: String) { self.tag = tag }
        func execute(_ call: AIToolCall) async -> ToolOutcome { .ok("{\"by\":\"\(tag)\"}") }
    }

    @Test func routesKnownToolAndFallsBack() async throws {
        let router = ToolRouter(
            routes: ["graph_query": StubExecutor("graph")],
            fallback: StubExecutor("sql")
        )
        let graph = await router.execute(AIToolCall(id: "1", name: "graph_query", args: [:]))
        let sql = await router.execute(AIToolCall(id: "2", name: "run_sql", args: [:]))
        #expect(graph.resultJSON == "{\"by\":\"graph\"}")
        #expect(sql.resultJSON == "{\"by\":\"sql\"}")
    }

    @Test func unknownToolWithoutFallbackErrors() async throws {
        let router = ToolRouter(routes: [:])
        let outcome = await router.execute(AIToolCall(id: "1", name: "mystery", args: [:]))
        #expect(outcome.status == "error")
    }
}

/// Whether each graph load ran on the main thread.
private final class ThreadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    var onMain: [Bool] { lock.withLock { recorded } }
    func record(_ isMain: Bool) { lock.withLock { recorded.append(isMain) } }
}
