import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// What the rules find in the recorded plans. For each rule there is a plan
/// that meets it and one like it that does not.
@Suite("Findings in plans")
struct PlanFindingsTests {
    /// `orders` of the workloads, with what the catalog tells about it.
    private static func orders(indexes: [IndexInfo] = [], rows: Double? = 100_000) -> PlanSchema.Table {
        var table = PlanSchema.Table(columns: ["id", "customer_id", "product_id", "status", "total", "note"])
        table.indexes = [IndexInfo(name: "orders_customer_id", isUnique: false, columns: ["customer_id"])] + indexes
        table.rows = rows
        return table
    }

    private static func find(
        in graph: PlanGraph, of sql: String, tables: [String: PlanSchema.Table] = [:], driver: DriverID
    ) -> PlanFindings {
        var known: [Int: PlanSchema.Table] = [:]
        for id in PlanFindings.tablesToKnow(in: graph) {
            known[id] = graph.steps[id].object.flatMap { tables[$0.name] }
        }
        return PlanFindings.make(of: graph, statement: sql, tables: known, driver: driver)
    }

    private func postgres(
        _ name: String, _ server: String = "postgres16", measured: Bool = true, tables: [String: PlanSchema.Table] = [:]
    ) throws -> (graph: PlanGraph, findings: PlanFindings) {
        let statement = try #require(PostgresPlanWorkload.statements.first { $0.name == name })
        let graph = try PostgresPlanReaderTests.Recorded(statement: statement, server: server).graph(measured: measured)
        return (graph, Self.find(in: graph, of: statement.sql, tables: tables, driver: .postgres))
    }

    private func mysql(_ name: String, _ server: String) throws -> PlanFindings {
        let statement = try #require(MySQLPlanWorkload.statements.first { $0.name == name })
        let answer = try #require(try MySQLPlanFixture(server).answers[name])
        let reading = MySQLPlanReader.read(
            answer.plan, statement: statement.sql, objects: MySQLPlanWorkload.objects, schema: MySQLPlanWorkload.schema, driver: .mysql
        )
        guard case .plan(let graph, _) = reading else { throw CocoaError(.fileReadCorruptFile) }
        return Self.find(in: graph, of: statement.sql, tables: ["orders": Self.orders()], driver: .mysql)
    }

    private func sqlServer(_ name: String) throws -> PlanFindings {
        let statement = try #require(SQLServerPlanWorkload.statements.first { $0.name == name })
        let answer = try #require(try SQLServerPlanFixture.all.get().answers[name])
        guard case .plan(let graph, _) = SQLServerPlanReader.read(SQLServerPlanFixture.raw(answer.document)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Self.find(in: graph, of: statement.sql, tables: ["orders": Self.orders()], driver: .sqlserver)
    }

    private func fullReads(_ findings: PlanFindings) -> [PlanFinding.FullRead] {
        findings.list.compactMap { if case .fullRead(let read) = $0.observation { read } else { nil } }
    }

    private func spills(_ findings: PlanFindings) -> [PlanFinding.Spill] {
        findings.list.compactMap { if case .spill(let spill) = $0.observation { spill } else { nil } }
    }

    // MARK: Rows that were not expected

    @Test(arguments: PostgresPlanFixture.servers)
    func farMoreRowsThanExpected(server: String) throws {
        let (graph, findings) = try postgres("wrong-count", server)
        let finding = try #require(findings.list.first { if case .misestimate = $0.observation { true } else { false } })
        // The sort above has the same error from there.
        #expect(graph.steps[try #require(finding.step)].testName == "Seq Scan orders")
        #expect(finding.observation == .misestimate(expected: 500, actual: 50_000, isRepeated: false))
        #expect(findings.list.count { if case .misestimate = $0.observation { true } else { false } } == 1)
        #expect(try !postgres("wrong-count", server, measured: false).findings.list.contains {
            if case .misestimate = $0.observation { true } else { false }
        })
    }

    @Test(arguments: PostgresPlanFixture.servers)
    func farFewerRowsThanExpected(server: String) throws {
        let (graph, findings) = try postgres("nested-loop-kept-rows", server)
        let finding = try #require(findings.list.first)
        #expect(finding.observation == .misestimate(expected: 5_000, actual: 0, isRepeated: false))
        #expect(finding.step.map { graph.steps[$0].operation } == .nestedLoop)
    }

    /// A LIMIT, a window that stops, a bitmap whose rows are not counted, a
    /// merge join that goes back, and counts that are right.
    @Test(arguments: PostgresPlanFixture.servers)
    func aCountThatIsNotWrong(server: String) throws {
        for name in [
            "limit-after-a-sort", "limit-stops-early", "window-that-stops", "bitmap", "large-sort", "common-table-read-twice",
            "subquery-for-smallest-value", "join-of-three-tables",
        ] {
            let list = try postgres(name, server).findings.list
            #expect(!list.contains { if case .misestimate = $0.observation { true } else { false } }, "\(name)")
        }
    }

    // MARK: Tables read whole

    @Test(arguments: PostgresPlanFixture.servers)
    func aFullReadForFewRows(server: String) throws {
        let read = try #require(fullReads(postgres("nested-loop-full-reads", server).findings).first)
        #expect(read.table == "orders" && read.isMeasured)
        #expect(read.read == 2_000_000 && read.kept == 4_000 && read.runs == 20)
        // Processes that share the read do not repeat it.
        let shared = try #require(fullReads(postgres("parallel-group", server).findings).first)
        #expect(shared.runs == 1 && abs(shared.read - 100_000) < 3 && abs(shared.kept - 2_298) < 3)
    }

    /// The rows of the table come from the catalog, since the plan has none.
    @Test(arguments: PostgresPlanFixture.servers)
    func anEstimatedPlanOfPostgresNeedsTheTable(server: String) throws {
        let known = try postgres("one-step", server, measured: false, tables: ["orders": Self.orders()])
        let read = try #require(fullReads(known.findings).first)
        #expect(read.read == 100_000 && read.kept < 300 && !read.isMeasured && !read.isAtMost)
        #expect(read.columns == ["product_id"] && read.indexes.isEmpty)
        #expect(try postgres("one-step", server, measured: false).findings.list.isEmpty)
        let small = try postgres("one-step", server, measured: false, tables: ["orders": Self.orders(rows: 9_000)])
        #expect(small.findings.list.isEmpty)
    }

    @Test func theIndexesThatBeginWithTheSameColumn() throws {
        let indexes = [
            IndexInfo(name: "by_product", isUnique: false, columns: ["product_id", "status"]),
            IndexInfo(name: "by_status", isUnique: false, columns: ["status", "product_id"]),
        ]
        let read = try #require(fullReads(
            postgres("one-step", measured: false, tables: ["orders": Self.orders(indexes: indexes)]).findings
        ).first)
        #expect(read.indexes == ["by_product"])
    }

    @Test func aReadOfASmallTableOrOfAllRowsIsNone() throws {
        for server in PostgresPlanFixture.servers {
            for name in ["small-table", "large-sort", "partitions", "self-join"] {
                #expect(try fullReads(postgres(name, server).findings).isEmpty, "\(name)")
            }
        }
        #expect(try fullReads(sqlServer("scan")).isEmpty)
        for server in MySQLPlanFixture.servers {
            #expect(try fullReads(mysql("scan", server)).isEmpty, "\(server)")
        }
    }

    /// MariaDB expects every row to pass a condition on a column without
    /// statistics, so its estimate shows nothing.
    @Test(arguments: MySQLPlanFixture.servers)
    func aFullReadOnMySQL(server: String) throws {
        guard !server.hasPrefix("mariadb") else {
            #expect(try fullReads(mysql("scan-filter", server)).isEmpty)
            return
        }
        let read = try #require(fullReads(mysql("scan-filter", server)).first)
        #expect(read.table == "orders" && !read.isMeasured && read.columns == ["product_id"])
        #expect(read.read > 90_000 && read.kept < read.read * 0.101)
    }

    // MARK: Work on disk

    @Test(arguments: PostgresPlanFixture.servers)
    func workThatDidNotFitInMemory(server: String) throws {
        guard case .sort(let size?)? = try spills(postgres("large-sort", server).findings).first else {
            Issue.record("no sort")
            return
        }
        #expect(size > 10_000)
        guard case .hash(let parts?)? = try spills(postgres("hash-in-parts", server).findings).first else {
            Issue.record("no hash")
            return
        }
        #expect(parts > 1)
        guard case .grouping(let written?)? = try spills(postgres("groups-on-disk", server).findings).first else {
            Issue.record("no grouping")
            return
        }
        #expect(written > 0)
        // In memory, and not run.
        for name in ["window", "join-of-three-tables", "parallel-group"] {
            #expect(try spills(postgres(name, server).findings).isEmpty, "\(name)")
        }
        #expect(try spills(postgres("large-sort", server, measured: false).findings).isEmpty)
    }

    // MARK: Parts that run again and again

    @Test(arguments: PostgresPlanFixture.servers)
    func aPartThatRunsAgainAndAgain(server: String) throws {
        func repeated(_ name: String) throws -> (step: String, runs: Double)? {
            let (graph, findings) = try postgres(name, server)
            for finding in findings.list {
                if case .repeats(let runs, let time, let total, _) = finding.observation, let step = finding.step {
                    #expect(time >= total / 2)
                    return (graph.steps[step].testName, runs)
                }
            }
            return nil
        }
        let lookups = try #require(try repeated("nested-loop-lookups"))
        #expect(lookups == ("Index Scan orders", 2_000))
        // Its lookups are remembered and take little of the time.
        #expect(try repeated("nested-loop-remembered-lookups") == nil)
        #expect(try repeated("join-of-three-tables") == nil)
        // The finding about the table that is read says how often.
        #expect(try repeated("nested-loop-full-reads") == nil)
    }

    // MARK: Before the statement runs

    @Test(arguments: PostgresPlanFixture.servers)
    func planningThatTakesLongerThanRunning(server: String) throws {
        let observations = try postgres("many-joins", server).findings.list.map(\.observation)
        guard case .slowPlanning(let planning, let running, isKept: true)? = observations.first else {
            Issue.record("\(observations)")
            return
        }
        #expect(planning > running)
        // Longer as well, but a matter of microseconds.
        #expect(try postgres("wide-table", server).findings.list.isEmpty)
    }

    @Test func compilingThatTakesMostOfTheTime() throws {
        func compiles(_ server: String) throws -> Bool {
            try postgres("step-turned-off", server).findings.list.contains {
                if case .slowCompiling = $0.observation { true } else { false }
            }
        }
        #expect(try compiles("postgres16"))
        #expect(try !compiles("postgres19"))
    }

    // MARK: What the server suggests

    @Test func theIndexThatSQLServerMisses() throws {
        let findings = try sqlServer("scan-filter")
        #expect(findings.list.contains { finding in
            if case .serverSuggests(let index) = finding.observation { index.columns == ["product_id"] } else { false }
        })
        #expect(fullReads(findings).first?.read == 100_000)
        #expect(try sqlServer("scan").list.isEmpty)
    }

    // MARK: All plans

    @Test func theMostCostlyComesFirst() throws {
        for server in PostgresPlanFixture.servers {
            for statement in PostgresPlanWorkload.statements {
                for isMeasured in [true, false] {
                    let (graph, findings) = try postgres(statement.name, server, measured: isMeasured, tables: ["orders": Self.orders()])
                    let weights = findings.list.map(\.weight)
                    #expect(weights == weights.sorted(by: >), "\(statement.name)")
                    #expect(findings.hasNumbers)
                    #expect(findings.list.compactMap(\.step).allSatisfy { graph.steps.indices.contains($0) })
                }
            }
        }
    }

    /// SQLite states neither rows nor costs.
    @Test func aPlanWithoutNumbersIsNotChecked() {
        let step = PlanStep(
            id: 0, parent: nil, depth: 0, operation: .fullScan, nativeName: "SCAN orders",
            object: PlanObject(kind: .table, name: "orders", planName: "orders")
        )
        let findings = PlanFindings.make(
            of: PlanGraph(kind: .estimated, steps: [step]), statement: "SELECT * FROM orders WHERE product_id = 7", driver: .sqlite
        )
        #expect(findings == PlanFindings())
    }
}
