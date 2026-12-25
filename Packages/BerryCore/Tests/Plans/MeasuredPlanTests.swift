import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// The answers of a server that ran a statement and measured it. A file holds
/// the server's version, then the answers, each behind a line with a name and
/// the statement. They are what the servers sent, taken from the databases of
/// `MySQLPlanWorkload` and `SQLServerPlanWorkload`, and never edited.
struct MeasuredPlanFixture {
    var statement: String
    var plan: RawPlan
    var driver: DriverID

    init(_ name: String, _ server: String) throws {
        let file = PostgresPlanFixture.folder.appendingPathComponent("measured/\(server).txt")
        let parts = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n== ")
        let part = try #require(parts.first { $0.hasPrefix("\(name): ") })
        let lines = part.split(separator: "\n", maxSplits: 1)
        let document = lines[1].trimmingCharacters(in: .whitespacesAndNewlines)
        statement = String(lines[0].dropFirst(name.count + 2))
        guard server != "mssql2022" else {
            driver = .sqlserver
            plan = SQLServerPlanFixture.raw(document)
            return
        }
        driver = .mysql
        plan = RawPlan(
            format: .mysqlJSON, columns: [ColumnMeta(name: "EXPLAIN", declaredType: "")], rows: [[.text(document)]]
        )
    }

    func read() throws -> (graph: PlanGraph, summary: PlanSummary) {
        let reading = driver == .sqlserver
            ? SQLServerPlanReader.read(plan)
            : MySQLPlanReader.read(
                plan, statement: statement, objects: MySQLPlanWorkload.objects, schema: MySQLPlanWorkload.schema, driver: .mysql
            )
        guard case .plan(let graph, let summary) = reading else { throw CocoaError(.fileReadCorruptFile) }
        return (graph, summary)
    }

    /// With what the catalog tells about `orders`.
    func findings() throws -> [PlanFinding.Observation] {
        let graph = try read().graph
        var orders = PlanSchema.Table(columns: ["id", "customer_id", "product_id", "status", "total", "note"])
        orders.rows = 100_000
        var tables: [Int: PlanSchema.Table] = [:]
        for id in PlanFindings.tablesToKnow(in: graph) where graph.steps[id].object?.name == "orders" { tables[id] = orders }
        return PlanFindings.make(of: graph, statement: statement, tables: tables, driver: driver).list.map(\.observation)
    }
}

extension PlanGraph {
    fileprivate func step(_ name: String) throws -> PlanStep {
        try #require(steps.first { $0.nativeName.hasPrefix(name) }, "\(steps.map(\.nativeName))")
    }

    fileprivate func share(_ name: String) throws -> Double {
        try #require(weights.weights).shares[step(name).id]
    }
}

@Suite("Measured plans of MySQL, MariaDB and SQL Server")
struct MeasuredPlanTests {
    private static let mysql = ["mysql84", "mysql2610"]

    // MARK: MySQL

    @Test(arguments: mysql)
    func mySQLGivesAveragesOfOneRun(server: String) throws {
        let graph = try MeasuredPlanFixture("join-lookups", server).read().graph
        #expect(graph.kind == .actual)
        let lookup = try #require(try graph.step("Index lookup on o").measured)
        // 50 rows and about 0.03 ms in each of 2,000 runs.
        #expect(lookup.runs == 2_000 && lookup.rows == 100_000)
        #expect(try #require(lookup.time) > 50)
        let whole = try #require(graph.steps[0].measured?.time)
        #expect(graph.executionTime == whole)
        #expect(try graph.share("Index lookup on o") > 0.8)
        let sum = try #require(graph.weights.weights).shares.reduce(0, +)
        #expect(abs(sum - 1) < 0.001)
    }

    /// The time of a subquery in the list of columns is not in the step it
    /// stands below, which takes less than a millisecond here.
    @Test(arguments: mysql)
    func mySQLCountsASubqueryInTheOutputApart(server: String) throws {
        let graph = try MeasuredPlanFixture("subquery-in-output", server).read().graph
        let own = try #require(graph.steps[0].measured?.time), subquery = try #require(try graph.step("Aggregate").measured?.time)
        #expect(own < 1 && subquery > 200)
        #expect(try #require(graph.executionTime) >= own + subquery - 0.001)
        #expect(try graph.share("Table scan on o") > 0.5)
        #expect(try graph.share("Filter: (p.id <= 20)") < 0.01)
    }

    @Test(arguments: mysql)
    func mySQLMeasuresAnUpdateOfSeveralTables(server: String) throws {
        let graph = try MeasuredPlanFixture("update-join", server).read().graph
        #expect(graph.kind == .actual && graph.steps[0].operation == .modify)
        #expect(try graph.step("Index lookup on o").measured?.runs == 99)
    }

    @Test(arguments: mysql)
    func aFullReadThatMySQLMeasured(server: String) throws {
        // The condition was expected to keep fifty times as many rows, which
        // changed nothing: the read below it takes the time.
        #expect(try MeasuredPlanFixture("scan-filter", server).findings() == [.fullRead(PlanFinding.FullRead(
            table: "orders", read: 100_000, kept: 200, isMeasured: true, columns: ["product_id"]
        ))])
        #expect(try MeasuredPlanFixture("never", server).findings().isEmpty)
    }

    // MARK: MariaDB

    @Test func mariaDBCountsTheRowsBeforeTheCondition() throws {
        let fixture = try MeasuredPlanFixture("scan-filter", "mariadb118"), graph = try fixture.read().graph
        #expect(graph.kind == .actual)
        let read = try #require(graph.steps.first { $0.operation == .fullScan }?.measured)
        #expect(read.rows == 100_000 && read.runs == 1)
        // 12.318 ms of the storage engine and 1.732 ms besides.
        #expect(abs(try #require(read.time) - 14.05) < 0.01)
        #expect(try #require(graph.executionTime) > 14 && graph.planningTime.map { $0 < 1 } == true)
        // Which part of the time belongs to a step is not known for all.
        #expect(graph.weights == .noNumbers)
        #expect(try fixture.findings() == [.fullRead(PlanFinding.FullRead(
            table: "orders", read: 100_000, kept: 200, isMeasured: true, columns: ["product_id"]
        ))])
    }

    /// The times are those of all runs, and the rows those of one.
    @Test func mariaDBGivesTimesOfAllRuns() throws {
        let fixture = try MeasuredPlanFixture("join-lookups", "mariadb118"), graph = try fixture.read().graph
        let lookup = try #require(graph.steps.first { $0.operation == .indexSeek }?.measured)
        #expect(lookup.runs == 2_000 && lookup.rows == 100_000)
        let time = try #require(lookup.time)
        #expect(time > 46 && time < 47)
        let repeats = try fixture.findings().contains { if case .repeats(2_000, _, _, true) = $0 { true } else { false } }
        #expect(repeats)
    }

    @Test func mariaDBSaysThatASortWroteToFiles() throws {
        #expect(try MeasuredPlanFixture("sort", "mariadb118").findings().contains(.spill(.sort(kilobytes: nil))))
        // It keeps the few rows it needs.
        #expect(try MeasuredPlanFixture("sort-limit", "mariadb118").findings().isEmpty)
    }

    @Test func mariaDBMeasuresWrites() throws {
        for name in ["update", "delete"] {
            let findings = try MeasuredPlanFixture(name, "mariadb118").findings()
            #expect(!findings.contains { if case .misestimate = $0 { true } else { false } }, "\(name)")
            #expect(try MeasuredPlanFixture(name, "mariadb118").read().graph.kind == .actual)
        }
        // Measured as a whole, with no numbers for its one step.
        let insert = try MeasuredPlanFixture("insert", "mariadb118").read().graph
        #expect(insert.kind == .actual && insert.steps.allSatisfy { $0.measured == nil })
    }

    /// It read the row while it planned, and ran the table zero times.
    @Test func aRowThatMariaDBReadBeforeIsNotMeasured() throws {
        let fixture = try MeasuredPlanFixture("key-lookup", "mariadb118")
        #expect(try fixture.read().graph.steps.allSatisfy { $0.measured == nil })
        #expect(try fixture.findings().isEmpty)
    }

    // MARK: SQL Server

    @Test func sqlServerInRowMode() throws {
        let fixture = try MeasuredPlanFixture("subquery-in-output", "mssql2022"), graph = try fixture.read().graph
        #expect(graph.kind == .actual && graph.executionTime == 9)
        // From the cache, so the time it took to make is an old one.
        #expect(graph.planningTime == nil)
        let spool = try #require(try graph.step("Table Spool").measured)
        #expect(spool.runs == 19 && spool.rows == 361 && spool.time == 9)
        // A step that takes no time of its own has no counters.
        #expect(try graph.step("Compute Scalar").measured == nil)
        let scan = try graph.step("Clustered Index Scan")
        #expect(scan.measured?.rows == 3_800 && scan.value("ActualRowsRead") == "100000")
        #expect(try graph.share("Clustered Index Scan") > 0.6)
    }

    /// The hash took 4 ms over a scan of 6 ms.
    @Test func sqlServerCountsABatchStepAlone() throws {
        let graph = try MeasuredPlanFixture("columns-stored", "mssql2022").read().graph
        #expect(try graph.step("Hash Match").measured?.time == 10)
        #expect(try graph.step("Clustered Index Scan").measured?.time == 6)
        #expect(abs(try graph.share("Hash Match") - 0.4) < 0.001)
    }

    /// The threads of an exchange count the time they wait.
    @Test func sqlServerDoesNotShareOutTheTimeOfThreads() throws {
        let graph = try MeasuredPlanFixture("parallel", "mssql2022").read().graph
        #expect(graph.weights == .noNumbers && graph.executionTime == 1_095)
        let scans = graph.steps.filter { $0.nativeName == "Clustered Index Scan" }
        let first = try #require(scans.first?.measured)
        #expect(first.rows == 100_000 && first.runs == 1)
        #expect(try graph.step("Table Spool").measured?.runs == 1_994)
    }

    @Test func workThatSQLServerDidOnDisk() throws {
        let sort = try MeasuredPlanFixture("sort-spill", "mssql2022").findings()
        // 40 pages of 8 kB.
        #expect(sort.contains(.spill(.sort(kilobytes: 320))))
        let hash = try MeasuredPlanFixture("hash-spill", "mssql2022").findings()
        #expect(hash.contains(.spill(.hash(parts: nil))))
        #expect(try MeasuredPlanFixture("group", "mssql2022").findings().isEmpty)
    }

    @Test func aFullReadThatSQLServerMeasured() throws {
        let fixture = try MeasuredPlanFixture("scan-filter", "mssql2022")
        // Made for this run, unlike the others.
        #expect(try fixture.read().graph.planningTime == 63)
        let findings = try fixture.findings()
        #expect(findings.contains(.slowPlanning(planning: 63, running: 9, isKept: true)))
        #expect(findings.contains(.fullRead(PlanFinding.FullRead(
            table: "orders", read: 100_000, kept: 200, isMeasured: true, columns: ["product_id"]
        ))))
    }

    @Test func aWriteThatSQLServerMeasured() throws {
        let (graph, summary) = try MeasuredPlanFixture("update-trigger", "mssql2022").read()
        #expect(graph.kind == .actual && summary.hidesTriggers)
        #expect(graph.steps[0].operation == .modify)
    }
}
