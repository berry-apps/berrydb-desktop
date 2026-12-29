import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Comparing plans")
struct PlanComparisonTests {
    private func postgres(_ name: String, _ server: String = "postgres16", measured: Bool = true) throws -> PlanGraph {
        let statement = try #require(PostgresPlanWorkload.statements.first { $0.name == name })
        return try PostgresPlanReaderTests.Recorded(statement: statement, server: server).graph(measured: measured)
    }

    private func compare(_ before: PlanGraph, _ after: PlanGraph) throws -> PlanComparison {
        try #require(PlanComparison.make(before: before, after: after))
    }

    /// The changed rows as `change: step -> step`.
    private func changes(_ before: PlanGraph, _ after: PlanGraph) throws -> [String] {
        try compare(before, after).rows.filter { $0.change != .same }.map { row in
            let names = [row.before.map { before.steps[$0].testName }, row.after.map { after.steps[$0].testName }]
            return "\(row.change): " + names.map { $0 ?? "-" }.joined(separator: " -> ")
        }
    }

    @Test func aPlanOfMariaDBIsKeptAsOneInAnyCase() {
        for version in ["11.8.10-MariaDB-ubu2404", "11.8.10-mariadb"] { #expect(KeptPlan.Engine(.mysql, version: version) == .mariadb) }
        #expect(KeptPlan.Engine(.mysql, version: "8.4.13") == .mysql && KeptPlan.Engine(.mysql, version: nil) == .mysql)
    }

    /// The other steps are not marked, and none is lost.
    @Test(arguments: PostgresPlanFixture.servers)
    func aNewIndexMarksTheStepThatReadsTheTable(server: String) throws {
        for measured in [true, false] {
            let before = try postgres("before-an-index", server, measured: measured)
            let after = try postgres("after-an-index", server, measured: measured)
            #expect(try changes(before, after) == ["replaced: Seq Scan orders -> Index Scan orders"])
            let comparison = try compare(before, after)
            #expect(comparison.rows.count == before.steps.count && before.steps.count > 3)
            #expect(comparison.isWithinNoise == false && !comparison.comparesReadsOnly)
        }
    }

    @Test(arguments: PostgresPlanFixture.servers)
    func everyStepIsInTheComparisonOnce(server: String) throws {
        let graphs = try PostgresPlanWorkload.statements.map { try postgres($0.name, server) }
        for (before, after) in zip(graphs, graphs.dropFirst()) {
            let rows = try compare(before, after).rows
            #expect(rows.compactMap(\.before) == Array(before.steps.indices))
            #expect(rows.compactMap(\.after) == Array(after.steps.indices))
            #expect(try compare(before, before).hasSameSteps)
        }
    }

    @Test func aStepThatIsAddedOrRemoved() throws {
        let sort = try postgres("large-sort"), scan = try postgres("wrong-count")
        #expect(try compare(sort, scan).hasSameSteps)
        let one = try postgres("one-step")
        #expect(try changes(one, sort) == ["added: - -> Sort"])
        #expect(try changes(sort, one) == ["removed: Sort -> -"])
    }

    // MARK: Totals

    private func plan(_ kind: PlanKind, time: Double? = nil, cost: Double? = nil) -> PlanGraph {
        let step = PlanStep(id: 0, parent: nil, depth: 0, operation: .fullScan, nativeName: "Seq Scan")
        let weights = cost.flatMap { PlanWeights(basis: .cost, values: [$0], charges: [[]]) }
        return PlanGraph(kind: kind, steps: [step], weights: weights.map(PlanWeighing.weighed) ?? .noNumbers, executionTime: time)
    }

    @Test func smallDifferencesInTimeAreNoChange() throws {
        func isNoise(_ before: Double, _ after: Double) throws -> Bool? {
            try compare(plan(.actual, time: before), plan(.actual, time: after)).isWithinNoise
        }
        #expect(try isNoise(100, 114) == true && isNoise(114, 100) == true && isNoise(0, 0) == true)
        #expect(try isNoise(100, 120) == false && isNoise(120, 100) == false)
        #expect(try isNoise(0.2, 0.9) == true && isNoise(2, 20) == false)
    }

    @Test func whatTheTotalsAre() throws {
        let measured = plan(.actual, time: 20), estimated = plan(.estimated, cost: 50)
        #expect(try compare(measured, plan(.actual, time: 10)).total == .time(before: 20, after: 10))
        #expect(try compare(estimated, plan(.estimated, cost: 5)).total == .cost(before: 50, after: 5))
        let mixed = try compare(estimated, measured)
        #expect(mixed.total == .estimatedAndMeasured && mixed.isWithinNoise == nil && mixed.hasSameSteps)
        #expect(try compare(plan(.estimated), estimated).total == .unknown)
    }

    /// MySQL gives an estimated plan by tables and a measured one by the steps
    /// it runs.
    @Test func anEstimatedAndAMeasuredPlanOfMySQL() throws {
        let answer = try #require(try MySQLPlanFixture("mysql84").answers["join-lookups"])
        let sql = try #require(MySQLPlanWorkload.statements.first { $0.name == "join-lookups" }?.sql)
        func read(_ plan: RawPlan) throws -> PlanGraph {
            try KeptPlan(plan, engine: .mysql, statement: sql).read(objects: MySQLPlanWorkload.objects).graph
        }
        let comparison = try compare(read(answer.plan), read(MeasuredPlanFixture("join-lookups", "mysql84").plan))
        #expect(comparison.comparesReadsOnly && comparison.hasSameSteps && comparison.rows.count == 2)
        #expect(comparison.total == .estimatedAndMeasured)
    }

    // MARK: Plans that are kept

    @Test func aKeptPlanReadsAsBefore() throws {
        for (name, server, engine) in [
            ("join-lookups", "mysql84", KeptPlan.Engine.mysql), ("sort", "mariadb118", .mariadb), ("sort-spill", "mssql2022", .sqlserver),
        ] {
            let fixture = try MeasuredPlanFixture(name, server)
            let kept = KeptPlan(
                fixture.plan, engine: engine, statement: fixture.statement, serverVersion: "1", database: "shop",
                takenAt: Date(timeIntervalSince1970: 1_000)
            )
            let again = try KeptPlan(stored: #require(kept.stored))
            #expect(again == kept)
            #expect(try again.read(objects: MySQLPlanWorkload.objects).graph.steps == fixture.read().graph.steps, "\(name)")
        }
        let sqlite = RawPlan(
            format: .sqliteQueryPlan, columns: ["id", "parent", "notused", "detail"].map { ColumnMeta(name: $0, declaredType: "") },
            rows: [[.int(2), .int(0), .int(0), .text("SCAN orders")]]
        )
        let kept = KeptPlan(sqlite, engine: .sqlite, statement: "SELECT * FROM orders")
        #expect(kept.raw.rows == sqlite.rows)
        #expect(try kept.read().graph.steps.count == 1)
    }

    @Test func aKeptPlanOfAQueryInPlaceOfAWriteSaysSo() throws {
        var kept = try KeptPlan(MeasuredPlanFixture("scan-filter", "mysql84").plan, engine: .mysql, statement: "SELECT 1")
        let unmarked = try #require(kept.stored)
        #expect(!unmarked.contains("standsForWrite"))
        #expect(try KeptPlan(stored: unmarked).standsForWrite == nil)
        kept.standsForWrite = true
        let marked = try #require(kept.stored)
        #expect(try KeptPlan(stored: marked) == kept)
    }

    @Test func aDamagedPlanIsRefused() throws {
        let plan = try MeasuredPlanFixture("scan-filter", "mysql84").plan
        let kept = try #require(KeptPlan(plan, engine: .mysql, statement: "SELECT 1").stored)
        #expect(throws: KeptPlan.Problem.damaged) { try KeptPlan(stored: String(kept.dropLast(20))) }
        let cut = RawPlan(format: .mysqlJSON, columns: [], rows: [[.text(#"{"query_block": {"#)]])
        #expect(throws: KeptPlan.Problem.damaged) { try KeptPlan(cut, engine: .mysql, statement: "SELECT 1").read() }
        #expect(throws: KeptPlan.Problem.noSteps) {
            try KeptPlan(RawPlan(format: .postgresJSON, columns: [], rows: [[.text("[]")]]), engine: .postgres, statement: "").read()
        }
    }

    @Test func aFileTellsItsEngine() throws {
        func engine(_ text: String) throws -> KeptPlan.Engine { try KeptPlan(file: Data(text.utf8)).engine }
        func text(_ plan: RawPlan) throws -> String { try #require(plan.rows.first?.first?.displayString) }
        let showplan = try text(MeasuredPlanFixture("count", "mssql2022").plan)
        #expect(try engine(showplan) == .sqlserver)
        #expect(try KeptPlan(file: Data(showplan.utf8)).serverVersion?.hasPrefix("16.0.") == true)
        let wide = try #require(("<?xml version=\"1.0\" encoding=\"utf-16\"?>" + showplan).data(using: .utf16))
        #expect(try KeptPlan(file: wide).engine == .sqlserver)
        #expect(try engine(text(MeasuredPlanFixture("scan-filter", "mysql84").plan)) == .mysql)
        #expect(try engine(text(MeasuredPlanFixture("scan-filter", "mariadb118").plan)) == .mariadb)
        for (server, expected) in [("mysql84", KeptPlan.Engine.mysql), ("mysql2610", .mysql), ("mariadb118", .mariadb)] {
            let answer = try #require(try MySQLPlanFixture(server).answers["join-lookups"])
            #expect(try engine(answer.text) == expected, "\(server)")
        }
        #expect(try engine(#"[{"Plan": {"Node Type": "Seq Scan"}}]"#) == .postgres)
        for other in ["", "SELECT 1", "{}", "[]", "{\"a\": 1}"] {
            #expect(throws: KeptPlan.Problem.unknownFile, "\(other)") { try engine(other) }
        }
    }

    @Test func theTablesOfAPlan() throws {
        #expect(try postgres("join-of-three-tables").tables.map(\.name).sorted() == ["customers", "orders", "products"])
    }
}
