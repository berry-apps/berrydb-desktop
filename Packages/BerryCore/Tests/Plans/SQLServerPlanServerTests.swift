import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The statements of `SQLServerPlanWorkload` on real servers, each planned the
/// way the app does it and then run, so that what the steps say is compared
/// with what the server counted.
///
/// With `BERRYDB_RECORD_PLAN_FIXTURES=1` the answers of SQL Server 2022 are
/// written to `Fixtures`, which the tests without a server read:
///
///     BERRYDB_RECORD_PLAN_FIXTURES=1 scripts/test-docker.sh --service mssql --expect-label -- \
///         swift test --no-parallel --filter SQLServerPlanServerTests
@Suite("Structured plans on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerPlanServerTests {
    private static let records = ProcessInfo.processInfo.environment["BERRYDB_RECORD_PLAN_FIXTURES"] == "1"

    private func withWorkload(
        on server: TestServer, _ body: (any DriverConnection) async throws -> Void
    ) async throws {
        try await withPlanDatabase(
            of: SQLServerPlanWorkload.setup, dropping: "DROP DATABASE IF EXISTS", on: server.database,
            connect: { database in
                try await SQLServerDriver().connect(ConnectionConfig(
                    driver: .sqlserver, name: server.label, host: server.host, port: server.port,
                    username: server.username, password: server.password, database: database
                ))
            }, body: body
        )
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func workload(server: TestServer) async throws {
        try await withWorkload(on: server) { connection in
            let capturing = try #require(connection as? any PlanCapturing)
            let version = try await rows("SELECT CAST(SERVERPROPERTY('ProductVersion') AS varchar(40))", on: connection)
                .first?.first?.displayString ?? ""
            var fixture = SQLServerPlanFixture(version: version)
            for statement in SQLServerPlanWorkload.statements + SQLServerPlanWorkload.withoutFixture {
                let steps = try SQLServerDialect().planSteps(for: PlanRequest(statement: statement.sql, kind: .estimated))
                let plan = try await capturing.capturePlan(steps, in: nil)
                #expect(PlanReader.isPlan(plan.columns, plan.rows, of: statement.sql, driver: .sqlserver), "\(statement.name)")
                try await rows("BEGIN TRANSACTION", on: connection)
                try await rows("SET STATISTICS XML ON", on: connection)
                // The measured plan of each statement follows its rows.
                let measured = try await rows(statement.sql, on: connection).compactMap { $0.first?.displayString }
                    .filter { $0.hasPrefix("<ShowPlanXML") }
                try await rows("SET STATISTICS XML OFF", on: connection)
                try await rows("ROLLBACK", on: connection)
                let answer = SQLServerPlanFixture.Answer(
                    document: plan.rows[0][0].displayString ?? "",
                    rowsRead: measured.map(RowsRead.init).reduce(into: [:]) { $0.merge($1.byTable, uniquingKeysWith: +) }
                )
                fixture.answers[statement.name] = answer
                #expect(answer.graph != nil || statement.name == "no-table", "\(statement.name)")
                #expect(answer.contradictions == [], "\(statement.name)")
                #expect(!(answer.graph?.steps ?? []).contains { $0.operation == .unknown }, "\(statement.name)")
            }
            func cautions(_ name: String) throws -> [PlanSummary.Caution] {
                let document = try #require(fixture.answers[name]).document
                guard case .plan(_, let summary) = SQLServerPlanReader.read(SQLServerPlanFixture.raw(document)) else { return [] }
                return summary.cautions
            }
            #expect(try cautions("function-plain") == [.leavesOutFunctions])
            #expect(try cautions("join-without-condition") == [.joinsWithoutCondition])
            #expect(try cautions("converted") == [.convertsValues])
            #expect(fixture.answers["procedure-one"]?.graph?.weights == .severalStatements)
            #expect(fixture.answers.values.reduce(0) { $0 + $1.wholeReads.count } >= 25)
            // `write` keeps those of `statements`.
            if Self.records, version.hasPrefix("16.") { try fixture.write() }
        }
    }
    /// The option is switched on for the whole session, so it has to be off
    /// again whatever became of the plan.
    @Test(arguments: TestServer.sqlServerFamily)
    func theSessionIsAsBefore(server: TestServer) async throws {
        try await withWorkload(on: server) { connection in
            let capturing = try #require(connection as? any PlanCapturing)
            func plan(_ statement: String) async throws -> RawPlan {
                let steps = try SQLServerDialect().planSteps(for: PlanRequest(statement: statement, kind: .estimated))
                return try await capturing.capturePlan(steps, in: nil)
            }
            // With SHOWPLAN_XML on this gives no rows at all.
            func options() async throws -> [[BerryValue]] { try await rows("DBCC USEROPTIONS", on: connection) }
            let before = try await options()
            #expect(before.count > 5)

            await #expect(throws: (any Error).self) { try await plan("SELECT * FROM no_such_table") }
            #expect(try await options() == before)

            // The server cannot be told to stop, so a plan can still arrive.
            var stoppedOnTheWay = 0
            let clock = ContinuousClock()
            for delay in [0, 1, 2, 3, 5, 10] {
                let sql = """
                    SELECT o.id FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products p ON p.id = o.product_id \
                    WHERE o.total > \(delay) ORDER BY p.name, c.name
                    """
                let task = Task {
                    _ = try? await plan(sql)
                    return clock.now
                }
                try await Task.sleep(for: .milliseconds(delay))
                let stop = clock.now
                task.cancel()
                if await task.value > stop, delay > 0 { stoppedOnTheWay += 1 }
                #expect(try await options() == before, "\(delay) ms")
            }
            #expect(stoppedOnTheWay > 0)

            for sql in [
                "CREATE USER plan_reader WITHOUT LOGIN", "GRANT SELECT ON orders TO plan_reader",
                "EXECUTE AS USER = 'plan_reader'",
            ] { try await rows(sql, on: connection) }
            await #expect(throws: PlanPermissionMissing.self) { try await plan("SELECT * FROM orders") }
            #expect(try await options() == before)
        }
    }
}

/// The rows that the operators of a measured plan took from each table.
private final class RowsRead: NSObject, XMLParserDelegate {
    private(set) var byTable: [String: Int] = [:]
    private var open: [(rows: Int, table: String?)] = []

    init(_ document: String) {
        super.init()
        let parser = XMLParser(data: Data(document.utf8))
        parser.delegate = self
        parser.parse()
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String]
    ) {
        if name == "RelOp" { open.append((0, nil)) }
        guard let last = open.indices.last else { return }
        if name == "RunTimeCountersPerThread" {
            open[last].rows += (attributes["ActualRowsRead"] ?? attributes["ActualRows"]).flatMap(Int.init) ?? 0
        }
        if name == "Object", open[last].table == nil { open[last].table = attributes["Table"].map(ShowplanDocument.unquoted) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard name == "RelOp", let step = open.popLast(), let table = step.table else { return }
        byTable[table, default: 0] += step.rows
    }
}
