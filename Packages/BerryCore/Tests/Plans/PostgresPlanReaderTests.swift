import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Postgres plans")
struct PostgresPlanReaderTests {
    struct Recorded: Sendable, CustomTestStringConvertible {
        var statement: PostgresPlanWorkload.Statement
        var server: String

        var testDescription: String { "\(statement.name) on \(server)" }

        func graph(measured: Bool) throws -> PlanGraph {
            let fixture = try PostgresPlanFixture(statement.name, server)
            return try PostgresPlanReader.graph(
                of: PostgresPlanFixture.raw(measured ? fixture.measured : fixture.estimated)
            )
        }
    }

    static let recorded = PostgresPlanFixture.servers.flatMap { server in
        PostgresPlanWorkload.statements.map { Recorded(statement: $0, server: server) }
    }

    /// One step and the steps below it, as the server writes them.
    private func step(
        _ type: String, cost: Double = 0, rows: Double = 1, _ others: [String: Any] = [:], _ below: [[String: Any]] = []
    ) -> [String: Any] {
        var step: [String: Any] = ["Node Type": type, "Startup Cost": 0, "Total Cost": cost, "Plan Rows": rows]
        step.merge(others) { $1 }
        if !below.isEmpty { step["Plans"] = below }
        return step
    }

    private func measured(
        _ type: String, time: Double, loops: Double = 1, _ others: [String: Any] = [:], _ below: [[String: Any]] = []
    ) -> [String: Any] {
        step(
            type, cost: 1, ["Actual Total Time": time, "Actual Loops": loops, "Actual Rows": 1].merging(others) { $1 },
            below
        )
    }

    private func graph(_ plan: [String: Any]) throws -> PlanGraph {
        let data = try JSONSerialization.data(withJSONObject: [["Plan": plan]])
        return try PostgresPlanReader.graph(of: PostgresPlanFixture.raw(String(decoding: data, as: UTF8.self)))
    }

    private func percents(_ graph: PlanGraph) -> [Int] {
        (graph.weights.weights?.shares ?? []).map { Int(($0 * 100).rounded()) }
    }

    // MARK: The tree

    /// The types and depths by another parser, to compare with.
    private func outline(_ document: String) throws -> [String] {
        func walk(_ plan: [String: Any], _ depth: Int) -> [String] {
            ["\(depth) \(plan["Node Type"] ?? "")"]
                + (plan["Plans"] as? [[String: Any]] ?? []).flatMap { walk($0, depth + 1) }
        }
        let elements = try JSONSerialization.jsonObject(with: Data(document.utf8)) as? [[String: Any]] ?? []
        return elements.flatMap { ($0["Plan"] as? [String: Any]).map { walk($0, 0) } ?? [] }
    }

    @Test(arguments: recorded)
    func everyStepIsReadAtItsPlace(_ recorded: Recorded) throws {
        let fixture = try PostgresPlanFixture(recorded.statement.name, recorded.server)
        for document in [fixture.estimated, fixture.measured] {
            let graph = try PostgresPlanReader.graph(of: PostgresPlanFixture.raw(document))
            let steps = graph.steps.map { step in
                "\(step.depth) \(step.attributes.first { $0.name == "Node Type" }?.values.first ?? "")"
            }
            #expect(try steps == outline(document))
            #expect(!steps.isEmpty)
            #expect(graph.steps.allSatisfy { $0.operation != .unknown })
            #expect(graph.steps.indices.allSatisfy { graph.steps[$0].id == $0 })
            for step in graph.steps {
                if let parent = step.parent { #expect(graph.steps[parent].depth == step.depth - 1) }
            }
        }
    }

    // MARK: Shares

    @Test(arguments: recorded)
    func theSharesAddUpToTheWhole(_ recorded: Recorded) throws {
        for isMeasured in [false, true] {
            let weighing = try recorded.graph(measured: isMeasured).weights
            guard let weights = weighing.weights else {
                let isExpected = switch weighing {
                case .stepTurnedOff: recorded.statement.name == "step-turned-off" && recorded.server == "postgres16"
                case .noNumbers: ["empty-table", "wide-table"].contains(recorded.statement.name)
                case .weighed: false
                }
                #expect(isExpected && !isMeasured, "\(weighing)")
                continue
            }
            #expect(weights.basis == (isMeasured ? .time : .cost))
            #expect(weights.shares.allSatisfy { $0 >= 0 && $0 <= 1 })
            #expect(abs(weights.shares.reduce(0, +) - 1) < 1e-9)
        }
    }

    @Test(arguments: recorded.filter { $0.statement.slowStep != nil })
    func theHeaviestStepIsTheSlowOne(_ recorded: Recorded) throws {
        for isMeasured in [false, true] {
            let graph = try recorded.graph(measured: isMeasured)
            let weights = try #require(graph.weights.weights)
            let name = graph.steps[weights.heaviest].testName
            #expect(name == recorded.statement.slowStep, "measured: \(isMeasured), \(percents(graph))")
        }
    }

    private let outer = ["Parent Relationship": "Outer"]
    private let inner = ["Parent Relationship": "Inner"]

    @Test func theInnerSideOfANestedLoopRunsForEveryOuterRow() throws {
        let graph = try graph(step("Nested Loop", cost: 1_000, rows: 100, [:], [
            step("Seq Scan", cost: 10, rows: 100, outer), step("Index Scan", cost: 8, inner),
        ]))
        #expect(percents(graph) == [19, 1, 80])
        #expect(graph.weights.weights?.heaviest == 2)
        // How often it runs is an estimate, and so is what the join is left
        // with.
        #expect(graph.weights.weights?.isApproximate == [true, false, true])
        #expect(graph.steps.map(\.estimate?.runs) == [1, 1, 100])
    }

    @Test func aNestedLoopForOneRowIsCertain() throws {
        let graph = try graph(step("Nested Loop", cost: 20, [:], [
            step("Seq Scan", cost: 10, outer), step("Index Scan", cost: 8, inner),
        ]))
        #expect(percents(graph) == [10, 50, 40])
        #expect(graph.weights.weights?.isApproximate == [false, false, false])
    }

    /// 1,000 runs of 5 are more than the join says it costs: it stops each of
    /// them at the first match.
    @Test func noStepGetsMoreThanTheOneAboveIt() throws {
        let graph = try graph(step("Nested Loop", cost: 50, ["Join Type": "Semi"], [
            step("Seq Scan", cost: 10, rows: 1_000, outer), step("Index Scan", cost: 5, inner),
        ]))
        #expect(percents(graph) == [0, 20, 80])
    }

    @Test func aLimitPaysOnlyForWhatItTakes() throws {
        let graph = try graph(step("Limit", cost: 10, [:], [
            step("Hash Join", cost: 100, outer, [step("Seq Scan", cost: 60, outer), step("Hash", cost: 20, inner)]),
        ]))
        #expect(percents(graph) == [0, 20, 60, 20])
        #expect(graph.weights.weights?.isApproximate == [false, true, true, true])
    }

    @Test func keptRowsAreReadOnce() throws {
        let graph = try graph(step("Nested Loop", cost: 1_000, [:], [
            step("Seq Scan", cost: 100, rows: 101, outer),
            // 100 + 100 times 0.0025 for each of 1,000 rows
            step("Materialize", cost: 100, rows: 1_000, inner, [step("Seq Scan", cost: 90, rows: 1_000, outer)]),
        ]))
        #expect(percents(graph) == [55, 10, 26, 9])
        #expect(graph.steps.map(\.estimate?.runs) == [1, 1, 101, nil])
    }

    @Test func aSubqueryRunsForEveryRowOrOnceWhenItIsHashed() throws {
        func plan(_ place: [String: Any], rows: Double, cost: Double) throws -> [Int] {
            percents(try graph(step("Seq Scan", cost: cost, rows: rows, place, [
                step("Aggregate", cost: 20, ["Parent Relationship": "SubPlan", "Subplan Name": "SubPlan 1"]),
            ])))
        }
        #expect(try plan(["Output": ["a", "(SubPlan 1)"]], rows: 10, cost: 400) == [50, 50])
        #expect(try plan(["Filter": "(NOT (hashed SubPlan 1))"], rows: 10, cost: 100) == [80, 20])
        #expect(try plan(["Filter": "(ANY (a = (hashed SubPlan 1).col1))"], rows: 10, cost: 100) == [80, 20])
        // For each row that is looked at, a number the plan does not have.
        #expect(try plan(["Filter": "((SubPlan 1) = 3)"], rows: 10, cost: 100) == [0, 100])
        // Another subquery with a longer number is the hashed one.
        #expect(try plan(["Filter": "((hashed SubPlan 12) OR (SubPlan 1))"], rows: 10, cost: 100) == [0, 100])
    }

    @Test func theTimeOfAllRunsCounts() throws {
        let graph = try graph(measured("Nested Loop", time: 100, [:], [
            measured("Seq Scan", time: 10, outer), measured("Index Scan", time: 0.08, loops: 1_000, inner),
            measured("Index Scan", time: 0, loops: 0),
        ]))
        #expect(percents(graph) == [10, 10, 80, 0])
        #expect(graph.steps[2].measured == PlanMeasurement(rows: 1_000, runs: 1_000, time: 80))
        #expect(graph.weights.weights?.isApproximate == [false, false, false, false])
    }

    @Test func processesSideBySideCountOnce() throws {
        let graph = try graph(measured("Gather", time: 100, [:], [
            measured("Nested Loop", time: 90, loops: 3, outer, [
                measured("Seq Scan", time: 30, loops: 3, outer), measured("Index Scan", time: 0.5, loops: 300, inner),
            ]),
        ]))
        // The lookups take 150 ms in all, 50 in each of three processes.
        #expect(percents(graph) == [10, 10, 30, 50])
    }

    @Test(arguments: [
        ("InitPlan 1 (returns $1)", "(a > $1)", "(b > $10)"),
        ("InitPlan 1", "(a > (InitPlan 1).col1)", "(b > (InitPlan 12).col1)"),
        ("InitPlan expr_1", "(a > (InitPlan expr_1).col1)", "(b > (InitPlan expr_12).col1)"),
    ])
    func aValueCountsWhereItIsAskedFor(name: String, use: String, other: String) throws {
        let graph = try graph(measured("Aggregate", time: 100, [:], [
            measured("Seq Scan", time: 60, ["Parent Relationship": "InitPlan", "Subplan Name": name]),
            measured("Hash Join", time: 95, outer, [
                measured("Seq Scan", time: 85, ["Parent Relationship": "Outer", "Filter": use]),
                measured("Hash", time: 5, ["Parent Relationship": "Inner", "Filter": other]),
            ]),
        ]))
        #expect(percents(graph) == [5, 60, 5, 25, 5])
        #expect(graph.steps[1].role == .valueBefore(name: name))
    }

    @Test func aSharedResultCountsAtItsReaders() throws {
        let shared: [String: Any] = ["Parent Relationship": "InitPlan", "Subplan Name": "CTE noted"]
        let graph = try graph(measured("Hash Join", time: 100, [:], [
            measured("Seq Scan", time: 60, shared),
            measured("CTE Scan", time: 70, ["Parent Relationship": "Outer", "CTE Name": "noted"]),
            measured("CTE Scan", time: 10, ["Parent Relationship": "Inner", "CTE Name": "noted"]),
        ]))
        #expect(percents(graph) == [20, 60, 18, 3])
        #expect(graph.steps[1].role == .sharedResult(name: "noted"))
        #expect(graph.steps[2].object?.kind == .derived)

        // Nothing reads what this one writes, so it runs after the rest.
        let writes = try self.graph(measured("Result", time: 60, [:], [measured("ModifyTable", time: 40, shared)]))
        #expect(percents(writes) == [60, 40])
    }

    @Test func aStepThatWasTurnedOffHidesTheCosts() throws {
        let scan = step("Seq Scan", cost: 10_000_003_065)
        #expect(try graph(scan).weights == .stepTurnedOff)
        #expect(try graph(scan.merging(["Actual Total Time": 5, "Actual Loops": 1]) { $1 }).weights.weights?.basis == .time)
        #expect(try graph(["Node Type": "Seq Scan"]).weights == .noNumbers)
    }

    // MARK: Steps

    @Test(arguments: [
        ("Aggregate", ["Strategy": "Plain", "Partial Mode": "Simple"], "Aggregate"),
        (
            "Aggregate", ["Strategy": "Hashed", "Partial Mode": "Partial", "Parallel Aware": true],
            "Parallel Partial HashAggregate"
        ),
        ("Aggregate", ["Strategy": "Sorted", "Partial Mode": "Finalize"], "Finalize GroupAggregate"),
        ("Hash Join", ["Join Type": "Left"], "Hash Left Join"), ("Hash Join", ["Join Type": "Inner"], "Hash Join"),
        ("Nested Loop", ["Join Type": "Anti"], "Nested Loop Anti Join"),
        ("Nested Loop", ["Join Type": "Inner"], "Nested Loop"),
        ("Index Only Scan", ["Scan Direction": "Backward"], "Index Only Scan Backward"),
        ("SetOp", ["Strategy": "Hashed", "Command": "Except All"], "HashSetOp Except All"),
        ("ModifyTable", ["Operation": "Delete"], "Delete"),
        ("Foreign Scan", ["Operation": "Update"], "Foreign Update"),
        ("Foreign Scan", ["Operation": "Select"], "Foreign Scan"),
    ] as [(String, [String: any Sendable], String)])
    func stepsHaveTheNamesOfTheTextFormat(type: String, values: [String: any Sendable], name: String) throws {
        #expect(try graph(step(type, values)).steps.first?.nativeName == name)
    }

    @Test func aStepThisVersionDoesNotKnowKeepsItsNameAndNumbers() throws {
        let graph = try graph(step("Quantum Scan", cost: 10, rows: 7, ["Relation Name": "orders", "Spin": ["up", "down"]]))
        #expect(graph.steps.first?.operation == .unknown)
        #expect(graph.steps.first?.nativeName == "Quantum Scan")
        #expect(graph.steps.first?.object?.name == "orders")
        #expect(graph.steps.first?.attributes.contains(PlanAttribute(name: "Spin", values: ["up", "down"])) == true)
        #expect(percents(graph) == [100])
    }

    @Test func anIndexWithoutAConditionIsReadWhole() throws {
        let index: [String: Any] = ["Index Name": "orders_pkey", "Relation Name": "orders", "Schema": "shop", "Alias": "o"]
        let whole = try #require(try graph(step("Index Only Scan", index)).steps.first)
        #expect(whole.operation == .fullIndexScan)
        #expect(whole.object == PlanObject(
            kind: .table, schema: "shop", name: "orders", planName: "o", index: .named("orders_pkey", coversTheRead: true)
        ))
        let search = try graph(step("Index Scan", index.merging(["Index Cond": "(id = 7)"]) { $1 })).steps.first
        #expect(search?.operation == .indexSeek)
        #expect(search?.condition == "(id = 7)")
    }

    @Test func readsBelowALimitMayStopEarlyUnlessASortTakesEverything() throws {
        func scan(below type: String, _ values: [String: Any] = [:]) throws -> Bool? {
            try graph(step("Limit", [:], [step(type, values, [step("Seq Scan", outer)])])).steps.last?.mayStopEarly
        }
        #expect(try scan(below: "Append") == true)
        #expect(try scan(below: "Aggregate", ["Strategy": "Sorted"]) == true)
        #expect(try scan(below: "Aggregate", ["Strategy": "Hashed"]) == false)
        #expect(try scan(below: "Sort") == false)
        #expect(try scan(below: "Hash") == false)
        #expect(try graph(step("Append", [:], [step("Seq Scan")])).steps.last?.mayStopEarly == false)
    }

    // MARK: What cannot be read

    @Test(arguments: [
        ("[{}]", PlanReadFailure.missing("Plan")), (#"[{"Plan": {}}]"#, .missing("Node Type")), ("{}", .notWellFormed),
        (#"[{"Plan": 7}]"#, .missing("Node Type")), (#"[{"Plan": {"Node Type": "Limit", "Plans": 1}}]"#, .missing("Plans")),
        (#"[{"Plan": {"Node Type": "Limit", "Below": {"Node Type": "Seq Scan"}}}]"#, .stepsLost), ("", .notWellFormed),
    ])
    func saysWhatIsWrong(document: String, failure: PlanReadFailure) {
        #expect(throws: failure) { try PostgresPlanReader.graph(of: PostgresPlanFixture.raw(document)) }
    }

    @Test func aDocumentThatWasCutOffIsNeverHalfAPlan() throws {
        let whole = try PostgresPlanFixture("one-step", "postgres16").estimated
        let trimmed = whole.trimmingCharacters(in: .whitespacesAndNewlines)
        for length in 0..<trimmed.count {
            #expect(throws: PlanReadFailure.notWellFormed) {
                try PostgresPlanReader.graph(of: PostgresPlanFixture.raw(String(trimmed.prefix(length))))
            }
        }
    }

    @Test func aStatementCanHaveNoPlan() throws {
        #expect(try PostgresPlanReader.graph(of: PostgresPlanFixture.raw("[\n]")).steps.isEmpty)
        #expect(try PostgresPlanReader.graph(of: PostgresPlanFixture.raw(#"["Utility Statement"]"#)).steps.isEmpty)
        #expect(throws: PlanReadFailure.missing("QUERY PLAN")) {
            try PostgresPlanReader.graph(of: RawPlan(
                format: .postgresJSON, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "JSON")], rows: []
            ))
        }
    }

    // MARK: Size

    /// On a task, whose thread has a small stack.
    @Test func aPlanOfManyLevelsIsRead() async throws {
        let levels = 900
        let document = "[{\"Plan\": " + (1...levels).reversed().map { level in
            #"{"Node Type": "Append", "Total Cost": \#(level), "Plan Rows": 1"# + (level > 1 ? #", "Plans": ["# : "")
        }.joined() + "}" + String(repeating: "]}", count: levels - 1) + "}]"
        let graph = try await Task.detached {
            try PostgresPlanReader.graph(of: PostgresPlanFixture.raw(document))
        }.value
        #expect(graph.steps.count == levels)
        #expect(graph.steps.last?.depth == levels - 1)
        #expect(abs((graph.weights.weights?.shares.reduce(0, +) ?? 0) - 1) < 1e-9)
    }

    private func append(of count: Int, outputs: Int) throws -> RawPlan {
        let output = (1...outputs).map { "events.column_\($0)" }
        let plan = step("Append", cost: Double(count) * 36, [:], (1..<count).map { number in
            step("Seq Scan", cost: 36, rows: 400, ["Relation Name": "events_\(number)", "Output": output])
        })
        let data = try JSONSerialization.data(withJSONObject: [["Plan": plan]])
        return PostgresPlanFixture.raw(String(decoding: data, as: UTF8.self))
    }

    @Test func morePlanThanAnyoneReadsIsLeftAsItIs() throws {
        let plan = try append(of: PlanReader.stepLimit + 1, outputs: 1)
        #expect(throws: PlanReadFailure.tooLarge) { try PostgresPlanReader.graph(of: plan) }
    }

    /// The time is printed. The limit only catches work that grows with the
    /// square of the steps.
    @Test(arguments: [(1_000, 5), (500, 200), (10_000, 5)])
    func aLargePlanIsReadWithoutAWait(steps: Int, outputs: Int) throws {
        let plan = try append(of: steps, outputs: outputs)
        var count = 0
        let time = try ContinuousClock().measure { count = try PostgresPlanReader.graph(of: plan).steps.count }
        print("\(steps) steps with \(outputs) outputs read in \(time)")
        #expect(count == steps)
        #expect(time < .seconds(20))
    }
}
