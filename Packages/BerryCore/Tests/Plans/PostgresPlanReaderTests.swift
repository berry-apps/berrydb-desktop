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
                case .weighed, .severalStatements: false
                }
                #expect(isExpected && !isMeasured, "\(weighing)")
                continue
            }
            #expect(weights.basis == (isMeasured ? .time : .cost))
            #expect(weights.shares.allSatisfy { $0 >= 0 && $0 <= 1 })
            #expect(abs(weights.shares.reduce(0, +) - 1) < 1e-9)
        }
    }

    /// Every step has its own part of the plan's cost or time and no more
    /// than it has itself, and what is certain to be in a step fits in there.
    @Test(arguments: recorded)
    func whatStepsHaveBelowThemFitsInThem(_ recorded: Recorded) throws {
        for isMeasured in [false, true] {
            let graph = try recorded.graph(measured: isMeasured)
            guard let weights = graph.weights.weights else { continue }
            // A statement that nothing reads the rows of runs after the plan.
            let roots = graph.steps.filter { $0.parent == nil }
            let whole = roots.reduce(0) { $0 + ((isMeasured ? $1.measured?.time : $1.estimate?.cost) ?? 0) }
            #expect(abs(weights.total - whole) <= 0.01 * Double(roots.count), "\(weights.total) of \(whole)")
            for step in graph.steps {
                let runs = step.estimate.map { $0.runs ?? .infinity } ?? 1
                let most = isMeasured ? step.measured?.time ?? 0 : (step.estimate?.cost ?? 0) * max(1, runs)
                #expect(weights.shares[step.id] * weights.total <= most * 1.01 + 0.01, "\(step.testName)")
            }
            // The first step below these can be given up.
            let canStop = ["Limit", "Merge Join", "Nested Loop"]
            let names = weights.overdrawn.map { graph.steps[$0].testName }
            #expect(names.filter { name in !canStop.contains { name.hasPrefix($0) } }.isEmpty, "measured: \(isMeasured)")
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

    /// The numbers of PostgreSQL 16 for a LIMIT over a sort in processes.
    @Test func aLimitSavesNothingOfWhatComesBeforeTheFirstRow() throws {
        let graph = try graph(step("Limit", cost: 14_235.97, rows: 100, ["Startup Cost": 14_224.3], [
            step("Gather Merge", cost: 46_915.42, rows: 280_190, ["Parent Relationship": "Outer", "Startup Cost": 14_224.3], [
                step("Sort", cost: 13_574.51, rows: 140_095, ["Parent Relationship": "Outer", "Startup Cost": 13_224.28], [
                    step("Seq Scan", cost: 7_869.95, rows: 140_095, outer),
                ]),
            ]),
        ]))
        #expect(percents(graph) == [0, 7, 38, 55])
        // Without a sort the read ends with the limit.
        let read = try self.graph(step("Limit", cost: 20, ["Startup Cost": 10], [
            step("Hash Join", cost: 1_010, ["Parent Relationship": "Outer", "Startup Cost": 10], [
                step("Seq Scan", cost: 800, outer),
                step("Hash", cost: 10, ["Parent Relationship": "Inner", "Startup Cost": 10], [step("Seq Scan", cost: 8, outer)]),
            ]),
        ]))
        #expect(percents(read) == [0, 10, 40, 10, 40])
    }

    @Test(arguments: recorded.filter { $0.statement.name == "limit-after-a-sort" })
    func aRealLimitAfterASortSavesNothing(_ recorded: Recorded) throws {
        let graph = try recorded.graph(measured: false)
        let weights = try #require(graph.weights.weights)
        #expect(graph.steps[weights.heaviest].testName == "Parallel Seq Scan orders")
        // What starting the processes costs, and next to nothing of the rows.
        let merge = try #require(graph.steps.first { $0.nativeName == "Gather Merge" }?.estimate)
        let sort = try #require(graph.steps.first { $0.nativeName == "Sort" }?.estimate)
        let share = weights.shares[graph.steps.first { $0.nativeName == "Gather Merge" }?.id ?? 0]
        let started = merge.startupCost - sort.startupCost
        #expect(started < merge.statedCost / 10)
        #expect(abs(share * weights.total - started) < started / 50)
    }

    /// The server gives the step below a condition that is looked at once the
    /// cost of the whole, with the value in it.
    @Test func aValueThatIsStatedTwiceCountsOnce() throws {
        let whole: [String: Any] = ["Startup Cost": 90]
        let graph = try graph(step("Result", cost: 100, whole.merging(["One-Time Filter": "$0"]) { $1 }, [
            step("Seq Scan", cost: 90, ["Parent Relationship": "InitPlan", "Subplan Name": "InitPlan 1 (returns $0)"]),
            step("Hash Join", cost: 100, whole.merging(outer) { $1 }, [step("Seq Scan", cost: 7, outer)]),
        ]))
        #expect(percents(graph) == [0, 90, 3, 7])
    }

    @Test func aSharedResultCountsAtTheStepThatHoldsIt() throws {
        let graph = try graph(measured("CTE Scan", time: 100, ["CTE Name": "noted"], [
            measured("Seq Scan", time: 96, ["Parent Relationship": "InitPlan", "Subplan Name": "CTE noted"]),
        ]))
        #expect(graph.weights.weights?.total == 100)
        #expect(percents(graph) == [4, 96])
    }

    @Test(arguments: recorded.filter { $0.statement.name == "update-with-trigger" })
    func theTimeOfARealTriggerIsOutsideTheSteps(_ recorded: Recorded) throws {
        let graph = try recorded.graph(measured: true)
        let time = try #require(graph.triggers.first?.time)
        #expect(graph.triggers.map(\.name) == ["stock_changed"])
        #expect(time > (graph.weights.weights?.total ?? 0))
        #expect(time <= graph.executionTime ?? 0)
    }

    @Test(arguments: recorded.filter { $0.statement.name == "window-that-stops" })
    func aRealWindowStopsTheReadBelow(_ recorded: Recorded) throws {
        let graph = try recorded.graph(measured: false)
        #expect(graph.steps.first { $0.object?.name == "orders" }?.mayStopEarly == true)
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
        let scan = step("Seq Scan", cost: 10_000_003_065, ["Startup Cost": 10_000_000_000])
        let found = try graph(scan)
        #expect(found.weights == .stepTurnedOff)
        #expect(found.steps.map(\.isTurnedOff) == [true])
        #expect(try graph(scan.merging(["Actual Total Time": 5, "Actual Loops": 1]) { $1 }).weights.weights?.basis == .time)
        #expect(try graph(["Node Type": "Seq Scan"]).weights == .noNumbers)
        // Only the step itself, not those that wait for it.
        let above = try graph(step("Limit", cost: 10_000_003_100, ["Startup Cost": 10_000_003_100], [
            step("Sort", cost: 10_000_003_200, ["Startup Cost": 10_000_003_100], [scan]),
        ]))
        #expect(above.weights == .stepTurnedOff)
        #expect(above.steps.map(\.isTurnedOff) == [false, false, true])
        let sort = try graph(step("Sort", cost: 10_000_000_200, ["Startup Cost": 10_000_000_100], [step("Seq Scan", cost: 90)]))
        #expect(sort.steps.map(\.isTurnedOff) == [true, false])
        let join = try graph(step("Nested Loop", cost: 10_000_000_900, ["Startup Cost": 10_000_000_000.42], [
            step("Seq Scan", cost: 90, outer), step("Index Scan", cost: 8, ["Startup Cost": 0.42].merging(inner) { $1 }),
        ]))
        #expect(join.steps.map(\.isTurnedOff) == [true, false, false])
    }

    /// Three times 100,000 rows with each other.
    @Test func aCostThatIsHonestIsNoSignOfAStepTurnedOff() throws {
        let kept = step("Materialize", cost: 3_000, rows: 100_000, inner, [step("Seq Scan", cost: 2_500, rows: 100_000, outer)])
        let pairs = step("Nested Loop", cost: 1.25e8, rows: 1e10, outer, [step("Seq Scan", cost: 2_500, rows: 100_000, outer), kept])
        let join = step("Nested Loop", cost: 1.25e13, rows: 1e15, outer, [pairs, kept])
        for plan in [
            join, step("Aggregate", cost: 1.5e13, ["Startup Cost": 1.5e13, "Strategy": "Plain"], [join]),
            step("Aggregate", cost: 1.5e13, ["Startup Cost": 1.5e13, "Strategy": "Hashed"], [join]),
            step("Sort", cost: 9e13, rows: 1e15, ["Startup Cost": 9e13], [join]),
            step("Merge Join", cost: 9e13, ["Startup Cost": 2e10], [join, step("Seq Scan", cost: 10, inner)]),
        ] {
            let graph = try graph(plan)
            #expect(graph.weights.weights != nil)
            #expect(graph.steps.filter(\.isTurnedOff).isEmpty)
        }
    }

    /// Since PostgreSQL 18 the server says it, and adds nothing to the cost.
    @Test func theServersOwnWordForAStepTurnedOffCounts() throws {
        let scan = step("Seq Scan", cost: 3_065, ["Disabled": true])
        #expect(try graph(scan).weights.weights != nil)
        #expect(try graph(scan).steps.map(\.isTurnedOff) == [true])
        let honest = step("Sort", cost: 3e10, ["Startup Cost": 2e10, "Disabled": false], [step("Seq Scan", cost: 90, ["Disabled": false])])
        #expect(try graph(honest).weights.weights != nil)
        #expect(try graph(honest).steps.map(\.isTurnedOff) == [false, false])
    }

    @Test(arguments: recorded.filter { $0.statement.name == "step-turned-off" })
    func aRealStepTurnedOffIsFound(_ recorded: Recorded) throws {
        #expect(try recorded.graph(measured: false).steps.filter(\.isTurnedOff).map(\.testName) == ["Seq Scan orders"])
    }

    @Test func triggersAreToldWithTheirTime() throws {
        let document = """
            [{"Plan": {"Node Type": "ModifyTable", "Actual Total Time": 0.082, "Actual Loops": 1, "Actual Rows": 0},
              "Triggers": [
                {"Trigger Name": "RI_ConstraintTrigger_a_1", "Constraint Name": "lines_order_id_fkey", "Relation": "orders",
                 "Time": 61.5, "Calls": 2},
                {"Trigger Name": "audit", "Relation": "orders", "Calls": 1}],
              "Execution Time": 62.5}]
            """
        let graph = try PostgresPlanReader.graph(of: PostgresPlanFixture.raw(document))
        #expect(graph.executionTime == 62.5)
        #expect(graph.triggers == [
            PlanTrigger(name: "RI_ConstraintTrigger_a_1", constraint: "lines_order_id_fkey", table: "orders", calls: 2, time: 61.5),
            PlanTrigger(name: "audit", constraint: nil, table: "orders", calls: 1, time: nil),
        ])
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

    /// Whether the scan of `a` and that of `b` are certain to be whole.
    private func areWhole(_ plan: [String: Any]) throws -> [String: Bool] {
        let scans = try graph(plan).steps.filter { $0.object?.kind == .table }
        return Dictionary(scans.map { ($0.object?.name ?? "", !$0.mayStopEarly) }) { $0 && $1 }
    }

    private func scan(_ table: String, _ values: [String: Any] = [:]) -> [String: Any] {
        step("Seq Scan", ["Relation Name": table].merging(values) { $1 })
    }

    /// `row_number() <= 5` over 100,000 rows reads 5, and a value that is
    /// worked out first can rule a whole table out.
    @Test func aConditionAboveCanEndOrSkipARead() throws {
        #expect(try areWhole(step("WindowAgg", [:], [scan("a", outer)])) == ["a": true])
        #expect(try areWhole(step("WindowAgg", ["Run Condition": "(row_number() OVER (?) <= 5)"], [scan("a", outer)])) == ["a": false])
        let sorted = step("Sort", outer, [scan("a", outer)])
        #expect(try areWhole(step("WindowAgg", ["Run Condition": "(x)"], [sorted])) == ["a": true])
        #expect(try areWhole(step("Result", [:], [scan("a", outer)])) == ["a": true])
        // Not even a sort is started.
        #expect(try areWhole(step("Result", ["One-Time Filter": "(InitPlan 1).col1"], [sorted])) == ["a": false])
    }

    @Test(arguments: [
        ("Inner", false, false), ("Semi", false, false), ("Left", true, false), ("Anti", true, false), ("Right", false, true),
        ("Right Anti", false, true), ("Full", true, true),
    ])
    func aSideOfAHashJoinIsSkippedWhenTheOtherIsEmpty(type: String, outerIsWhole: Bool, innerIsWhole: Bool) throws {
        let join = step("Hash Join", ["Join Type": type], [scan("a", outer), step("Hash", inner, [scan("b", outer)])])
        #expect(try areWhole(join) == ["a": outerIsWhole, "b": innerIsWhole])
    }

    /// The cost of a join is for two inputs with rows. A LIMIT counts there.
    @Test func whatOnlyAnEmptyInputEndsIsToldApart() throws {
        func marks(_ plan: [String: Any]) throws -> [Bool] {
            try graph(plan).steps.filter { $0.object?.kind == .table }.map(\.isWholeUnlessEmpty)
        }
        let join = step("Hash Join", ["Join Type": "Inner"].merging(outer) { $1 }, [
            scan("a", outer), step("Hash", inner, [scan("b", outer)]),
        ])
        #expect(try marks(join) == [true, true])
        #expect(try marks(step("Limit", [:], [join])) == [false, true])
        #expect(try marks(step("Merge Join", [:], [scan("a", outer), scan("b", inner)])) == [false, false])
        #expect(try marks(step("Sort", [:], [scan("a", outer)])) == [false])
        // These can leave out a table that has rows, and a sort with it.
        let sorted = step("Sort", outer, [scan("a", outer)])
        #expect(try marks(step("Result", ["One-Time Filter": "$0"], [scan("a", outer)])) == [false])
        #expect(try marks(step("Result", ["One-Time Filter": "$0"], [sorted])) == [false])
        #expect(try marks(step("Append", [:], [scan("a", ["Filter": "(month = $0)"])])) == [false])
        #expect(try marks(step("Nested Loop", [:], [scan("a", outer), scan("b", inner)])) == [false, true])
        // A subquery that adds up takes every row each time it runs.
        let subquery: [String: Any] = ["Parent Relationship": "SubPlan", "Subplan Name": "SubPlan 1", "Strategy": "Plain"]
        #expect(try marks(step("Result", ["Output": "(SubPlan 1)"], [step("Aggregate", subquery, [scan("a", outer)])])) == [true])
        #expect(try marks(step("Result", ["Output": "(SubPlan 1)"], [step("Result", subquery, [scan("a", outer)])])) == [false])
    }

    @Test func otherStepsLeaveOutWhatIsNotNeeded() throws {
        #expect(try areWhole(step("Nested Loop", [:], [scan("a", outer), scan("b", inner)])) == ["a": true, "b": false])
        #expect(try areWhole(step("Merge Join", [:], [scan("a", outer), scan("b", inner)])) == ["a": false, "b": false])
        #expect(try areWhole(step("SetOp", [:], [scan("a", outer), scan("b", inner)])) == ["a": false, "b": false])
        #expect(try areWhole(step("SetOp", [:], [scan("a", outer)])) == ["a": true])
        // Partitions that a value rules out during the run.
        let value = ["Filter": "(month = (InitPlan 1).col1)"].merging(["Parent Relationship": "Member"]) { $1 }
        #expect(try areWhole(step("Append", [:], [scan("a", value), scan("b", ["Filter": "(month = 3)"])])) == ["a": false, "b": true])
        #expect(try areWhole(step("Append", [:], [scan("a", ["Filter": "(month = $0)"])])) == ["a": false])
        let subquery: [String: Any] = ["Parent Relationship": "SubPlan", "Subplan Name": "SubPlan 1"]
        #expect(try areWhole(scan("a", ["Filter": "(NOT (hashed SubPlan 1))", "Plans": [scan("b", subquery)]])) == ["a": true, "b": false])
    }

    /// Read no further than its reader does.
    @Test func aSharedResultIsWholeWhenOneReaderTakesAllOfIt() throws {
        func shared(_ name: String, _ below: [String: Any]) -> [String: Any] {
            step("Append", ["Parent Relationship": "InitPlan", "Subplan Name": "CTE \(name)"], [below])
        }
        func reader(_ name: String, _ values: [String: Any] = [:]) -> [String: Any] {
            step("CTE Scan", ["CTE Name": name].merging(values) { $1 })
        }
        #expect(try areWhole(step("Sort", [:], [shared("x", scan("a")), reader("x", outer)])) == ["a": true])
        #expect(try areWhole(step("Append", [:], [shared("x", scan("a")), step("Limit", [:], [reader("x")])])) == ["a": false])
        #expect(try areWhole(step("Append", [:], [shared("x", scan("a")), step("Limit", [:], [reader("x")]), reader("x")])) == ["a": true])
        // One that reads another.
        #expect(try areWhole(step("Append", [:], [shared("x", scan("a")), shared("y", reader("x")), reader("y")])) == ["a": true])
        // By EXISTS, which takes one row.
        let exists: [String: Any] = ["Parent Relationship": "InitPlan", "Subplan Name": "InitPlan 2"]
        #expect(try areWhole(step("Result", [:], [shared("x", scan("a")), reader("x", exists)])) == ["a": false])
        // What writes goes on to the end without a reader.
        let writes = step("ModifyTable", ["Parent Relationship": "InitPlan", "Subplan Name": "CTE w"], [scan("a", outer)])
        #expect(try areWhole(step("Result", [:], [writes])) == ["a": true])
    }

    /// A measured plan tells whether a step ran.
    @Test func aStepThatRanWasNotLeftOut() throws {
        func plan(_ loops: Double) throws -> [String: Bool] {
            try areWhole(measured("Hash Join", time: 3, ["Join Type": "Left"], [
                measured("Seq Scan", time: 1, ["Relation Name": "a"].merging(outer) { $1 }),
                measured("Hash", time: 1, loops: loops, inner, [
                    measured("Seq Scan", time: 1, loops: loops, ["Relation Name": "b"].merging(outer) { $1 }),
                ]),
            ]))
        }
        #expect(try plan(1) == ["a": true, "b": true])
        #expect(try plan(0) == ["a": true, "b": false])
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
        let nodes = (1...levels).reversed().map { level -> String in
            let children = level > 1 ? #", "Plans": ["# : ""
            return #"{"Node Type": "Append", "Total Cost": \#(level), "Plan Rows": 1\#(children)"#
        }
        let ends = String(repeating: "]}", count: levels - 1)
        let document = #"[{"Plan": \#(nodes.joined())}\#(ends)}]"#
        let graph = try await Task.detached {
            try PostgresPlanReader.graph(of: PostgresPlanFixture.raw(document))
        }.value
        #expect(graph.steps.count == levels)
        #expect(graph.steps.last?.depth == levels - 1)
        let shares: [Double] = graph.weights.weights?.shares ?? []
        let sum: Double = shares.reduce(0, +)
        #expect(abs(sum - 1) < 1e-9)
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

    /// Short values take the most memory for their length.
    @Test func aDocumentOfManyShortValuesIsLeftAsItIs() throws {
        let values = Array(repeating: "1", count: OrderedJSON.partLimit).joined(separator: ",")
        let document = "[{\"Plan\": {\"Node Type\": \"Result\", \"Output\": [\(values)]}}]"
        #expect(document.utf8.count < OrderedJSON.planSizeLimit)
        #expect(throws: PlanReadFailure.tooLarge) { try PostgresPlanReader.graph(of: PostgresPlanFixture.raw(document)) }
    }

    @Test func readingEndsWhenNobodyWaitsForIt() async throws {
        let plan = try append(of: 5_000, outputs: 5)
        let work = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try PostgresPlanReader.graph(of: plan)
        }
        await #expect(throws: PlanReadFailure.cancelled) { try await work.value }
    }

    /// The time is printed. Before each name was looked up in all steps, for
    /// which 300 values took a second and these would take minutes.
    @Test(arguments: ["InitPlan", "SubPlan"])
    func aPlanWithManyValuesIsReadWithoutAWait(kind: String) throws {
        let count = 4_000
        let uses = (1...count).map { "((\(kind) \($0)).col1 > 5)" }.joined(separator: " AND ")
        let below = (1...count).map { number in
            measured("Aggregate", time: 0.01, ["Parent Relationship": kind, "Subplan Name": "\(kind) \(number)"])
        }
        let data = try JSONSerialization.data(withJSONObject: [["Plan": measured("Seq Scan", time: 100, ["Filter": uses], below)]])
        let plan = PostgresPlanFixture.raw(String(decoding: data, as: UTF8.self))
        var graph: PlanGraph?
        let time = try ContinuousClock().measure { graph = try PostgresPlanReader.graph(of: plan) }
        print("\(count) values of the kind \(kind) read in \(time)")
        #expect(graph?.steps.count == count + 1)
        #expect(graph?.weights.weights != nil)
        #expect(time < .seconds(20))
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
