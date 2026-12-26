import BerryGraph
import Foundation
import Testing
@testable import BerryAI

@Suite("simulate_impact client tool")
struct SimulateImpactToolExecutorTests {
    /// `ImpactSimulator.Report` has no public initializer (it's only ever
    /// meant to be produced by `simulate`, not hand-built) — construct a real
    /// one-table graph and run the real simulator to get genuine values.
    private func realReport(table: String, workload: [String]) -> ImpactSimulator.Report {
        var graph = SchemaGraph()
        let nodeID = GraphID.node(.table, database: nil, name: table)
        graph.addNode(GraphNode(id: nodeID, kind: .table, name: table))
        return ImpactSimulator.simulate(changing: nodeID, in: graph, workload: workload)
    }

    @MainActor
    @Test func returnsTheReportAsFormattedJSON() async {
        var seenTable: String?
        let report = realReport(table: "orders", workload: ["SELECT * FROM orders", "SELECT * FROM orders"])
        let executor = SimulateImpactToolExecutor(simulateImpact: { table in
            seenTable = table
            return report
        })

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "simulate_impact", args: ["table": "orders"]))

        #expect(outcome.status == "ok")
        #expect(seenTable == "orders")
        #expect(outcome.resultJSON?.contains("orders") == true)
        #expect(outcome.resultJSON?.contains("\"total_call_count\":2") == true)
    }

    /// The panel says for every text whether the conversation gets values.
    @MainActor
    @Test(arguments: [false, true])
    func aStatementComesWithoutItsValuesWhereTheModelGetsNone(isMasked: Bool) async {
        let report = realReport(table: "orders", workload: ["SELECT 'zqann' FROM orders", "SELECT 'zqann', 2 FROM orders"])
        let executor = SimulateImpactToolExecutor(
            simulateImpact: { _ in report },
            withoutValues: { isMasked ? $0.replacingOccurrences(of: "zqann", with: "VALUE_1") : nil }
        )

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "simulate_impact", args: ["table": "orders"]))

        let json = outcome.resultJSON ?? ""
        #expect(json.contains("SELECT 'VALUE_1' FROM orders") == isMasked)
        #expect(json.contains("zqann") == !isMasked)
        #expect(json.components(separatedBy: MaskedStatements.note).count == (isMasked ? 2 : 1), "said once")
        #expect(json.contains("\"total_call_count\":2"))
    }

    @MainActor
    @Test func givesNoRequestAndSaysSo() async {
        let request = #"{"Operation": "GetItem", "TableName": "orders", "Key": {"id": {"S": "zqann"}}}"#
        let report = realReport(table: "orders", workload: [request, request, "SELECT * FROM orders"])
        let executor = SimulateImpactToolExecutor(simulateImpact: { _ in report })

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "simulate_impact", args: ["table": "orders"]))

        let json = outcome.resultJSON ?? ""
        #expect(!json.contains("zqann") && json.contains("SELECT * FROM orders"), "\(json)")
        #expect(json.contains("\"total_call_count\":1") && json.contains(StoredRequest.note(1)), "\(json)")
    }

    @MainActor
    @Test func rejectsAMissingTableArgument() async {
        let executor = SimulateImpactToolExecutor(simulateImpact: { _ in nil })
        let outcome = await executor.execute(AIToolCall(id: "c1", name: "simulate_impact", args: [:]))
        #expect(outcome.status == "error")
    }

    @MainActor
    @Test func reportsUnavailableWhenTheFeatureItselfIsGated() async {
        let executor = SimulateImpactToolExecutor(simulateImpact: { _ in nil })
        let outcome = await executor.execute(AIToolCall(id: "c1", name: "simulate_impact", args: ["table": "orders"]))
        #expect(outcome.status == "error")
    }

    @MainActor
    @Test func anUnrecognizedTableStillReturnsOkWithAnEmptyReport() async {
        // Matches WorkspaceViewModel.simulateImpact's own contract: nil only
        // means the feature is unavailable, never "no matches" for a table
        // name the simulator doesn't recognize. An empty graph (no node for
        // "ghost" at all) reproduces that "unknown node" case for real.
        let executor = SimulateImpactToolExecutor(simulateImpact: { _ in
            ImpactSimulator.simulate(changing: GraphID.node(.table, database: nil, name: "ghost"), in: SchemaGraph(), workload: [])
        })
        let outcome = await executor.execute(AIToolCall(id: "c1", name: "simulate_impact", args: ["table": "ghost"]))
        #expect(outcome.status == "ok")
        #expect(outcome.resultJSON?.contains("\"affected_tables\":[]") == true)
    }

    @MainActor
    @Test func aDeniedLeaseNeverInvokesTheSimulation() async {
        var invoked = false
        let executor = SimulateImpactToolExecutor(simulateImpact: { table in
            invoked = true
            return self.realReport(table: table, workload: [])
        })
        let deniedLease = AIExecutionLease(validate: { false })

        let outcome = await executor.execute(
            AIToolCall(id: "c1", name: "simulate_impact", args: ["table": "orders"]), lease: deniedLease
        )

        #expect(outcome == .denied)
        #expect(invoked == false)
    }
}
