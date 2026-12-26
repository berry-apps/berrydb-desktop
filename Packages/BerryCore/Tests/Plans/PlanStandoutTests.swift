import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// What the summary of a plan with numbers says stands out.
@Suite("What stands out in a plan")
struct PlanStandoutTests {
    private typealias Recorded = PostgresPlanReaderTests.Recorded

    private func standout(_ name: String, _ server: String, measured: Bool = false) throws -> PlanStandout {
        let statement = try #require(PostgresPlanWorkload.statements.first { $0.name == name })
        return try PlanStandout.make(of: Recorded(statement: statement, server: server).graph(measured: measured))
    }

    /// The statements whose slow step is known by how they are built.
    @Test(arguments: PostgresPlanReaderTests.recorded.filter { $0.statement.slowStep != nil })
    fileprivate func theSummaryNamesTheSlowStep(_ recorded: PostgresPlanReaderTests.Recorded) throws {
        for isMeasured in [false, true] {
            let graph = try recorded.graph(measured: isMeasured)
            let heaviest = try #require(graph.weights.weights?.heaviest)
            #expect(graph.steps[heaviest].testName == recorded.statement.slowStep)
            let work: PlanWork
            switch PlanStandout.make(of: graph).finding {
            case .heaviest(let found, let share, _):
                #expect(share >= 0.25)
                work = found
            case .onlyStep(let found, _): work = found
            // A fast run is not worth pointing at a step.
            case .small where isMeasured: continue
            case let other:
                Issue.record("measured: \(isMeasured), \(other)")
                continue
            }
            let table = graph.steps[heaviest].object?.name
            switch work {
            case .readingAll(let name, _), .reading(let name), .readingIndex(_, let name), .readingThrough(let name, _),
                .searching(let name, _), .searchingAgain(let name, _, _), .readingAgain(let name, _),
                .readingManyTimes(let name), .fetching(let name), .fetchingAgain(let name, _), .searchingManyTimes(let name, _),
                .fetchingManyTimes(let name), .writing(let name):
                #expect(name == table)
            case .joining, .joiningMany, .sorting, .grouping, .indexing: #expect(table == nil)
            case .other(let name): #expect(name == graph.steps[heaviest].nativeName)
            }
        }
    }

    @Test(arguments: PostgresPlanFixture.servers)
    func aPlanOfOneStepHasNoShare(server: String) throws {
        let scan = try standout("one-step", server)
        guard case .onlyStep(.readingAll("orders", _), let rows?) = scan.finding else {
            Issue.record("\(scan)")
            return
        }
        #expect(rows > 0)
        #expect(!scan.marksHeaviest)
        guard case .onlyStep(.searching("orders", index: "orders_pkey"), rows: 1) = try standout("one-step-by-index", server).finding
        else {
            Issue.record("not looked up")
            return
        }
    }

    @Test func aStepThatIsTurnedOffMakesCostsUseless() throws {
        #expect(try standout("step-turned-off", "postgres16").finding == .stepTurnedOff)
        #expect(try !standout("step-turned-off", "postgres16").marksHeaviest)
        #expect(try standout("step-turned-off", "postgres19").finding != .stepTurnedOff)
    }

    /// The plan does not say how often the subquery runs, and its cost says
    /// that it is more than once.
    @Test(arguments: PostgresPlanFixture.servers)
    func aSubqueryThatRunsAnUnknownNumberOfTimes(server: String) throws {
        guard case .heaviest(.readingManyTimes("orders"), _, isApproximate: true) = try standout("subquery-in-filter", server).finding
        else {
            Issue.record("\(try standout("subquery-in-filter", server))")
            return
        }
    }

    // MARK: Plans made for the test

    private func graph(_ plan: String) throws -> PlanGraph {
        try PostgresPlanReader.graph(of: PostgresPlanFixture.raw("[{\"Plan\": \(plan)}]"))
    }

    private func scan(_ table: String, cost: Double, rows: Double = 10, _ more: String = "") -> String {
        """
        {"Node Type": "Seq Scan", "Relation Name": "\(table)", "Startup Cost": 0, "Total Cost": \(cost), \
        "Plan Rows": \(rows)\(more)}
        """
    }

    private func join(_ type: String, cost: Double, _ sides: String...) -> String {
        """
        {"Node Type": "\(type)", "Startup Cost": 0, "Total Cost": \(cost), "Plan Rows": 10, "Plans": \
        [\(sides.joined(separator: ", "))]}
        """
    }

    private let outer = #", "Parent Relationship": "Outer""#
    private let inner = #", "Parent Relationship": "Inner""#

    @Test func aCheapPlanGetsNoWarning() throws {
        let cheap = PlanStandout.make(of: try graph(join("Hash Join", cost: 99, scan("a", cost: 80, outer), scan("b", cost: 5, inner))))
        #expect(cheap.finding == .small)
        #expect(cheap.total == 99)
        #expect(!cheap.marksHeaviest)
        let dear = PlanStandout.make(of: try graph(join("Hash Join", cost: 101, scan("a", cost: 80, outer), scan("b", cost: 5, inner))))
        #expect(dear.marksHeaviest)
        guard case .heaviest(.readingAll(of: "a", finding: nil), let share, false) = dear.finding else {
            Issue.record("\(dear)")
            return
        }
        #expect(abs(share - 80.0 / 101) < 0.001)
    }

    @Test func noStepIsCalledHeavyWhenAllAreAlike() throws {
        let parts = (0..<8).map { scan("part\($0)", cost: 100 + ($0 == 3 ? 5 : 0), #", "Parent Relationship": "Member""#) }
        let standout = PlanStandout.make(of: try graph(
            #"{"Node Type": "Append", "Startup Cost": 0, "Total Cost": 850, "Plan Rows": 80, "Plans": [\#(parts.joined(separator: ","))]}"#
        ))
        guard case .spread(.readingAll(of: "part3", finding: nil), let share, false) = standout.finding else {
            Issue.record("\(standout)")
            return
        }
        #expect(share < 0.25)
    }

    private func work(_ plan: String) throws -> PlanWork { PlanWork(of: 0, in: try graph(plan)) }

    @Test func aJoinIsNamedByItsTables() throws {
        let a = scan("a", cost: 1, outer), b = scan("b", cost: 1, inner)
        for type in ["Hash Join", "Merge Join", "Nested Loop"] {
            #expect(try work(join(type, cost: 100, a, b)) == .joining("a", "b"))
        }
        let hash = #"{"Node Type": "Hash", "Startup Cost": 0, "Total Cost": 1, "Plan Rows": 1, "Parent Relationship": "Inner", "Plans": [\#(b)]}"#
        #expect(try work(join("Hash Join", cost: 100, a, hash)) == .joining("a", "b"))
        let both = join("Hash Join", cost: 50, a, b).dropLast() + outer + "}"
        #expect(try work(join("Hash Join", cost: 100, String(both), scan("c", cost: 1, inner))) == .joiningMany(3))
        // A subquery in the output is no side of the join.
        #expect(try work(join("Hash Join", cost: 100, a, b, scan("c", cost: 1, #", "Parent Relationship": "SubPlan""#)))
            == .joining("a", "b"))
        let values = #"{"Node Type": "Result", "Startup Cost": 0, "Total Cost": 1, "Plan Rows": 1, "Parent Relationship": "Outer"}"#
        #expect(try work(join("Nested Loop", cost: 100, values, b)) == .other("Nested Loop"))
    }

    @Test func aSortIsNamedByTheRowsItGets() throws {
        #expect(try work(join("Sort", cost: 100, scan("a", cost: 1, rows: 5_000, outer))) == .sorting(rows: 5_000))
        #expect(try work(join("Aggregate", cost: 100, scan("a", cost: 1, rows: 5_000, outer))) == .grouping(rows: 5_000))
        #expect(try work(join("Materialize", cost: 100, scan("a", cost: 1, outer))) == .other("Materialize"))
    }

    /// Every process counts as a run of a parallel step, which still goes
    /// through the table once.
    @Test func aParallelScanIsNoRepeatedOne() throws {
        let loops = #", "Actual Rows": 5, "Actual Loops": 3, "Actual Total Time": 4"#
        #expect(try work(scan("a", cost: 1, loops)) == .readingAgain("a", times: PlanRepeats(times: 3)))
        #expect(try work(scan("a", cost: 1, loops + #", "Parallel Aware": true"#)) == .readingAll(of: "a"))
    }

    // MARK: The summary

    @Test func theSummaryOfTheReader() throws {
        func summary(_ plan: String) throws -> PlanSummary? {
            let raw = PostgresPlanFixture.raw(plan)
            guard case .plan(_, let summary) = PlanReader.read(raw, statement: "", objects: [], driver: .postgres) else { return nil }
            return summary
        }
        let insert = """
            [{"Plan": {"Node Type": "ModifyTable", "Operation": "Insert", "Relation Name": "a", "Startup Cost": 0, "Total Cost": 0.01, \
            "Plan Rows": 1, "Plans": [{"Node Type": "Result", "Startup Cost": 0, "Total Cost": 0.01, "Plan Rows": 1}]}}]
            """
        #expect(try summary(insert)?.hidesTriggers == true)
        #expect(try summary(#"[{"Plan": {"Node Type": "Result", "Startup Cost": 0, "Total Cost": 0.01, "Plan Rows": 1}}]"#)
            == PlanSummary(finding: .readsNoTable))
        #expect(try summary("[{\"Plan\": \(scan("a", cost: 1))}]")?.hidesTriggers == false)
        #expect(try summary("[") == nil)
    }

    @Test func aTypedExplainIsToldApartByWhatCameBack() {
        func isPlan(_ value: BerryValue, _ statement: String, _ driver: DriverID = .postgres) -> Bool {
            PlanReader.isPlan([ColumnMeta(name: "QUERY PLAN", declaredType: "")], [[value]], of: statement, driver: driver)
        }
        #expect(isPlan(.json("[]"), "explain (format json) SELECT 1"))
        #expect(!isPlan(.text("Seq Scan on a"), "EXPLAIN (ANALYZE, BUFFERS) SELECT 1"))
        #expect(!isPlan(.json("[]"), #"SELECT x AS "QUERY PLAN" FROM t"#))
        #expect(!isPlan(.json("[]"), "EXPLAIN (FORMAT JSON) SELECT 1", .mysql))
    }

    @Test func aParameterIsFoundOutsideOfTexts() {
        #expect(PlanReader.parameter(in: "SELECT * FROM t WHERE id = $1 AND b = $2") == "$1")
        #expect(PlanReader.parameter(in: "SELECT '$1', $$ $1 $$, $tag$ $2 $tag$ -- $3") == nil)
    }
}
