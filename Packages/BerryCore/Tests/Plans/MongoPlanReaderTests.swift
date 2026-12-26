import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// With the answers of real servers in `Fixtures`: mongod 7.0.50 and 9.0.9, and
/// a mongos of 9.0.9 with two shards. The collection `orders` has 100,000
/// documents there, 10 for each value of `n`, and 2,000 on the shards. The
/// answers from `union estimated` on are of smaller collections.
@Suite("Plans of MongoDB")
struct MongoPlanReaderTests {
    private static let servers = ["mongo7", "mongo9"]

    private func read(_ name: String, in server: String) throws -> (graph: PlanGraph, reads: PlanSummary.DocumentReads) {
        let file = PostgresPlanFixture.folder.appendingPathComponent("\(server).txt")
        let part = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n== ").first { $0.hasPrefix(name + " ==") }
        let document = try #require(part).components(separatedBy: " ==\n").last ?? ""
        return try read(document)
    }

    private func read(_ document: String) throws -> (graph: PlanGraph, reads: PlanSummary.DocumentReads) {
        let raw = RawPlan(format: .mongoJSON, columns: [ColumnMeta(name: "explain", declaredType: "JSON")], rows: [[.json(document)]])
        guard case .plan(let graph, let summary) = MongoPlanReader.read(raw), case .readsDocuments(let reads) = summary.finding
        else { throw CocoaError(.fileReadCorruptFile, userInfo: ["plan": document.prefix(200)]) }
        return (graph, reads)
    }

    private func outline(_ graph: PlanGraph) -> [String] {
        graph.steps.map { String(repeating: "  ", count: $0.depth) + $0.nativeName }
    }

    @Test(arguments: servers) func aFindWithoutAnIndexReadsEveryDocument(server: String) throws {
        let (graph, reads) = try read("scan estimated", in: server)
        #expect(outline(graph) == ["COLLSCAN"])
        #expect(graph.kind == .estimated && graph.steps[0].measured == nil && graph.steps[0].examined == nil)
        #expect(reads.whole == ["orders"] && reads.indexes.isEmpty && reads.measured == nil)
    }

    @Test(arguments: servers) func anIndexIsNamed(server: String) throws {
        let (graph, reads) = try read("index estimated", in: server)
        #expect(outline(graph) == ["FETCH", "  IXSCAN"])
        #expect(graph.steps[1].operation == .indexSeek)
        #expect(graph.steps[1].object?.index == .named("n_1", coversTheRead: false))
        #expect(reads.whole.isEmpty && reads.searched == ["orders"] && reads.indexes == ["n_1"])
    }

    @Test(arguments: servers) func aMeasuredFindHasWhatItExaminedAndReturned(server: String) throws {
        let (graph, reads) = try read("scan measured", in: server)
        #expect(graph.kind == .actual)
        #expect(graph.steps[0].examined?.documents == 100_000 && graph.steps[0].measured?.rows == 10)
        #expect(reads.measured?.documents == 100_000 && reads.measured?.keys == 0 && reads.measured?.returned == 10)
        let findings = PlanFindings.make(of: graph, statement: "", tables: [:], driver: .mongodb)
        #expect(findings.list.contains {
            guard case .fullRead(let read) = $0.observation else { return false }
            return read.hasDocuments && read.read == 100_000 && read.kept == 10
        })
    }

    @Test(arguments: servers) func anIndexScanCountsItsKeysOnce(server: String) throws {
        let (graph, reads) = try read("two ranges measured", in: server)
        #expect(outline(graph) == ["SUBPLAN", "  FETCH", "    OR", "      IXSCAN", "      IXSCAN"])
        #expect(graph.steps.map(\.examined?.keys) == [nil, nil, nil, 1, 10])
        #expect(reads.measured?.keys == 11 && reads.measured?.documents == 11)
        #expect(reads.indexes == ["_id_", "n_1"])
    }

    @Test(arguments: servers) func aPipelineHasItsStagesInOrder(server: String) throws {
        for run in ["estimated", "measured"] {
            let (graph, reads) = try read("pipeline \(run)", in: server)
            let lookup = try #require(graph.steps.first { $0.nativeName == "$lookup" })
            var main: [String] = [], stage: Int? = lookup.id
            while let id = stage {
                main.append(graph.steps[id].nativeName)
                stage = graph.steps[id].parent
            }
            #expect(main == ["$lookup", "$group", "$sort", "$facet"])
            // What the server runs before the pipeline is below its first stage.
            let first = try #require(graph.steps.first { $0.parent == lookup.id })
            #expect(first.nativeName == "PROJECTION_SIMPLE")
            #expect(lookup.object?.name == "customers")
            #expect(graph.steps.compactMap(\.facetName) == ["a", "b"])
            // Only the measured stage tells how it finds the other documents.
            #expect(reads.indexes == (run == "measured" ? ["_id_", "n_1"] : ["n_1"]))
            #expect(reads.unclear == (run == "measured" ? [] : ["customers"]))
            #expect(reads.measured?.documents == (run == "measured" ? 21 : nil))
        }
    }

    @Test(arguments: servers) func aUnionHasThePlanOfTheOtherCollection(server: String) throws {
        for run in ["estimated", "measured"] {
            let (graph, reads) = try read("union \(run)", in: server)
            #expect(outline(graph) == ["$unionWith", "  LIMIT", "    COLLSCAN", "  FETCH", "    IXSCAN"])
            #expect(graph.steps[0].object?.name == "customers")
            #expect(!graph.steps[0].attributes.contains { $0.name == "$unionWith" })
            #expect(reads.whole == ["customers"] && reads.mayStopEarly && reads.searched == ["orders"])
        }
        #expect(try read("union measured", in: server).reads.measured?.documents == 510)
    }

    /// 9.0.9 has a stage of its own for it, 7.0.50 the one of the pipeline.
    @Test(arguments: servers) func aLookupWithoutAnIndexReadsTheOtherCollection(server: String) throws {
        let (graph, reads) = try read("lookup without index measured", in: server)
        #expect(graph.steps[0].operation == .nestedLoop && graph.steps[0].object?.name == "customers")
        #expect(reads.whole == ["customers"] && reads.indexes == ["n_1"] && reads.unclear.isEmpty)
        #expect(reads.measured?.documents == (server == "mongo7" ? 5_010 : 510))
        let planned = try read("lookup without index estimated", in: server).reads
        #expect(planned.whole == (server == "mongo7" ? [] : ["customers"]))
        #expect(planned.unclear == (server == "mongo7" ? ["customers"] : []))
        #expect(try read("graph measured", in: server).reads.unclear == ["customers"])
    }

    @Test(arguments: servers) func anIndexThatIsGoneThroughIsNoSearch(server: String) throws {
        let (graph, reads) = try read("whole index measured", in: server)
        #expect(outline(graph) == ["FETCH", "  IXSCAN"] && graph.steps[1].operation == .fullIndexScan)
        #expect(reads.wholeIndex == "n_1")
        // The first five entries are enough here.
        #expect(try read("whole index and limit measured", in: server).reads.wholeIndex == nil)
        #expect(try read("distinct measured", in: server).graph.steps.map(\.nativeName) == [
            "$groupByDistinctScan", "PROJECTION_COVERED", "DISTINCT_SCAN",
        ])
    }

    /// 9.0.9 measures other stages than the ones it plans with, under the same
    /// numbers.
    @Test func aSlotBasedPlanIsMeasuredByItsNumbers() throws {
        let (graph, reads) = try read("count measured", in: "mongo9")
        #expect(outline(graph) == ["PROJECTION_DEFAULT", "  GROUP", "    COLLSCAN"])
        #expect(graph.steps.map(\.measured?.rows) == [1, 1, 100_000])
        #expect(graph.steps[2].examined?.documents == 100_000)
        #expect(reads.measured?.documents == 100_000)
        let group = try read("group measured", in: "mongo9")
        #expect(outline(group.graph) == ["$sort", "  GROUP", "    FETCH", "      IXSCAN"])
        #expect(group.reads.measured?.documents == 500 && group.reads.measured?.keys == 500)
    }

    @Test func eachShardHasItsStagesUnderItsName() throws {
        let (graph, reads) = try read("sharded find measured", in: "mongo9sharded")
        #expect(outline(graph) == [
            "SHARD_MERGE", "  sha", "    SHARDING_FILTER", "      COLLSCAN", "  shb", "    SHARDING_FILTER", "      COLLSCAN",
        ])
        #expect(graph.steps.compactMap(\.shardName) == ["sha", "shb"])
        #expect(graph.steps.filter { $0.nativeName == "COLLSCAN" }.map(\.examined?.documents) == [1_038, 962])
        #expect(reads.measured?.documents == 2_000 && reads.measured?.returned == 10)
        #expect(try read("sharded one estimated", in: "mongo9sharded").graph.steps.map(\.nativeName) == [
            "SINGLE_SHARD", "sha", "EXPRESS_IXSCAN",
        ])
    }

    @Test func aGroupOfShardsIsMergedOnTop() throws {
        for run in ["estimated", "measured"] {
            let (graph, _) = try read("sharded group \(run)", in: "mongo9sharded")
            #expect(outline(graph) == [
                "$sort", "  $group", "    $mergeCursors",
                "      sha", "        GROUP", "          SHARDING_FILTER", "            COLLSCAN",
                "      shb", "        GROUP", "          SHARDING_FILTER", "            COLLSCAN",
            ])
        }
    }

    @Test func aUnionOfShardsHasBothCollectionsOfEach() throws {
        for run in ["estimated", "measured"] {
            let (graph, reads) = try read("union \(run)", in: "mongo9sharded")
            let lines = outline(graph)
            #expect(lines[..<3] == ["$unionWith", "  $limit", "    $mergeCursors"])
            #expect(lines.filter { !$0.hasPrefix("    ") } == ["$unionWith", "  $limit", "  $mergeCursors"])
            #expect(graph.steps.compactMap(\.shardName).sorted() == ["sha", "sha", "shb", "shb"])
            #expect(reads.whole == ["customers"] && reads.indexes == ["n_1"])
        }
        // A shard does not count what the lookup reads on the others.
        #expect(try read("lookup without index measured", in: "mongo9sharded").reads.unclear == ["customers"])
    }

    @Test func aStageOfAnUnknownNameKeepsItsNameAndFields() throws {
        let (graph, reads) = try read("""
            {"queryPlanner": {"namespace": "shop.orders", "winningPlan": {"stage": "QUANTUM_SCAN", "spin": "up", "inputStage": \
            {"stage": "COLLSCAN", "direction": "forward"}}}}
            """)
        #expect(graph.steps[0].operation == .unknown && graph.steps[0].nativeName == "QUANTUM_SCAN")
        #expect(graph.steps[0].value("spin") == "up")
        #expect(outline(graph) == ["QUANTUM_SCAN", "  COLLSCAN"])
        #expect(reads.unknownStep == "QUANTUM_SCAN" && reads.whole == ["orders"])
    }

    @Test(arguments: servers) func everyAnswerIsRead(server: String) throws {
        let text = try String(contentsOf: PostgresPlanFixture.folder.appendingPathComponent("\(server).txt"), encoding: .utf8)
        let names = text.components(separatedBy: "\n== ").dropFirst().compactMap { $0.components(separatedBy: " ==\n").first }
        #expect(names.count > 20)
        for name in names {
            let graph = try read(name, in: server).graph
            #expect(!graph.steps.contains { $0.operation == .unknown && $0.nativeName != "$collStats" }, "\(name)")
            #expect((graph.kind == .actual) == name.hasSuffix("measured"), "\(name)")
        }
    }

    @Test func anAnswerWithoutAPlanIsNotTakenForOne() {
        let raw = RawPlan(format: .mongoJSON, columns: [ColumnMeta(name: "explain", declaredType: "JSON")], rows: [[.json("{\"ok\": 1}")]])
        guard case .unreadable = MongoPlanReader.read(raw) else {
            Issue.record("read as a plan")
            return
        }
    }
}
