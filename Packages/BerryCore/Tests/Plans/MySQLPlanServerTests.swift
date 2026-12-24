import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The statements of `MySQLPlanWorkload` on real servers, each planned and
/// then run, so that what the summary says is compared with what the server
/// counted.
///
/// With `BERRYDB_RECORD_PLAN_FIXTURES=1` the answers are written to
/// `Fixtures`, which the tests without a server read:
///
///     BERRYDB_RECORD_PLAN_FIXTURES=1 scripts/test-docker.sh --service mysql84 --service mysql2610 \
///         --service mariadb118 --expect-label -- swift test --filter MySQLPlanServerTests
@Suite("Structured plans on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLPlanServerTests {
    private static let records = ProcessInfo.processInfo.environment["BERRYDB_RECORD_PLAN_FIXTURES"] == "1"

    private func withWorkload(
        on server: TestServer, _ body: (any DriverConnection) async throws -> Void
    ) async throws {
        func connect(_ database: String?) async throws -> any DriverConnection {
            try await MySQLDriver().connect(ConnectionConfig(
                driver: .mysql, name: server.label, host: server.host, port: server.port,
                username: server.username, password: server.password, database: database
            ))
        }
        let admin = try await connect(server.database)
        let database = "berry_plans"
        var failure: (any Error)?
        do {
            try await rows("DROP DATABASE IF EXISTS \(database)", on: admin)
            try await rows("CREATE DATABASE \(database)", on: admin)
            let connection = try await connect(database)
            do {
                for sql in MySQLPlanWorkload.setup { try await rows(sql, on: connection) }
                try await body(connection)
            } catch {
                failure = error
            }
            await connection.close()
        } catch {
            failure = error
        }
        _ = try? await rows("DROP DATABASE IF EXISTS \(database)", on: admin)
        await admin.close()
        if let failure { throw failure }
    }

    private func plan(of statement: String, on connection: any DriverConnection) async throws -> RawPlan {
        let steps = try MySQLDialect().planSteps(
            for: PlanRequest(statement: statement, kind: .estimated, detail: .structured)
        )
        let answer = try await collect(connection.execute(steps.plan), format: steps.format)
        guard let fallback = steps.fallback, MySQLPlanReader.holdsNoPlan(answer) else { return answer }
        return try await collect(connection.execute(fallback), format: steps.format)
    }

    private func collect(_ events: AsyncThrowingStream<ResultEvent, any Error>, format: PlanFormat) async throws -> RawPlan {
        var plan = RawPlan(format: format, columns: [], rows: [])
        for try await event in events {
            if case .columns(let columns) = event { plan.columns = columns }
            if case .rows(let rows) = event { plan.rows += rows }
        }
        return plan
    }

    /// `Handler_read_rnd_next` and `Handler_read_next` since the session began.
    private func rowsRead(on connection: any DriverConnection) async throws -> (table: Int, index: Int) {
        let status = try await rows("SHOW SESSION STATUS LIKE 'Handler_read%next'", on: connection)
        func value(_ name: String) -> Int {
            status.first { $0[0].displayString == name }.flatMap { $0[1].displayString }.flatMap(Int.init) ?? 0
        }
        return (value("Handler_read_rnd_next"), value("Handler_read_next"))
    }

    @Test(arguments: TestServer.mysqlFamily)
    func workload(server: TestServer) async throws {
        try await withWorkload(on: server) { connection in
            let version = try await rows("SELECT VERSION()", on: connection).first?.first?.displayString ?? ""
            var fixture = MySQLPlanFixture(version: version)
            // What reading the counters adds to them.
            let first = try await rowsRead(on: connection), second = try await rowsRead(on: connection)
            for statement in MySQLPlanWorkload.statements {
                let plan = try await plan(of: statement.sql, on: connection)
                try await rows("START TRANSACTION", on: connection)
                let before = try await rowsRead(on: connection)
                try await rows(statement.sql, on: connection)
                let after = try await rowsRead(on: connection)
                try await rows("ROLLBACK", on: connection)
                let answer = MySQLPlanFixture.Answer(
                    plan, readInTable: after.table - before.table - (second.table - first.table),
                    readInIndex: after.index - before.index - (second.index - first.index)
                )
                fixture.answers[statement.name] = answer
                // The rows as the driver gives them, not as a file keeps them.
                #expect(MySQLPlanWorkload.finding(plan, of: statement.sql) != nil, "\(statement.name)")
                #expect(
                    MySQLPlanWorkload.finding(plan, of: statement.sql) == MySQLPlanWorkload.finding(answer.plan, of: statement.sql),
                    "\(statement.name)"
                )
                if plan.columns.count == 1 {
                    #expect(PlanReader.isPlan(plan.columns, plan.rows, of: "EXPLAIN FORMAT=JSON \(statement.sql)", driver: .mysql))
                }
            }
            #expect(fixture.contradictions == [])
            #expect(fixture.wholeReads >= 4)
            let numbers = version.split(separator: ".").prefix(2).joined()
            let name = (version.contains("MariaDB") ? "mariadb" : "mysql") + numbers
            if Self.records, MySQLPlanFixture.servers.contains(name) { try fixture.write(to: name) }
        }
    }

    /// The servers run the subquery to plan the statement around it.
    @Test(arguments: TestServer.mysqlFamily)
    func aPlanEndsAtItsBound(server: TestServer) async throws {
        let connection = try await MySQLDriver().connect(ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        defer { Task { await connection.close() } }
        let readOnly = try #require(connection as? any ReadOnlyExecuting)
        try await readOnly.prepareReadOnly()
        let isMariaDB = try await rows("SELECT VERSION()", on: connection).first?.first?.displayString?.contains("MariaDB")
        // MariaDB has no `EXPLAIN ANALYZE`.
        for form in ["FORMAT=JSON"] + (isMariaDB == true ? [] : ["ANALYZE"]) {
            let started = ContinuousClock.now
            await #expect("\(form)") {
                for try await _ in readOnly.executeReadOnly(
                    "EXPLAIN \(form) SELECT * FROM (SELECT SLEEP(10)) AS d", timeout: .milliseconds(200)
                ) {}
            } throws: { error in
                if case .cancelled? = error as? DriverError { true } else { false }
            }
            #expect(ContinuousClock.now - started < .seconds(5), "\(form)")
        }
    }
}
