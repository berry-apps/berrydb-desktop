import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The statements of `PostgresPlanWorkload` on real servers.
///
/// With `BERRYDB_RECORD_PLAN_FIXTURES=1` the answers are written to
/// `Fixtures`, which the tests without a server read:
///
///     BERRYDB_RECORD_PLAN_FIXTURES=1 scripts/test-docker.sh --service postgres16 --service postgres19 \
///         --expect-label -- swift test --filter PostgresPlanServerTests
@Suite("Structured plans on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresPlanServerTests {
    private static let records = ProcessInfo.processInfo.environment["BERRYDB_RECORD_PLAN_FIXTURES"] == "1"

    /// `body` on a connection to a database of its own with the tables of the
    /// workload.
    private func withWorkload(
        on server: TestServer, _ body: (any DriverConnection) async throws -> Void
    ) async throws {
        func connect(_ database: String?) async throws -> any DriverConnection {
            try await PostgresDriver().connect(ConnectionConfig(
                driver: .postgres, name: server.label, host: server.host, port: server.port,
                username: server.username, password: server.password, database: database
            ))
        }
        let admin = try await connect(server.database)
        let database = "berry_plans"
        var failure: (any Error)?
        do {
            try await rows("DROP DATABASE IF EXISTS \(database) WITH (FORCE)", on: admin)
            try await rows("CREATE DATABASE \(database)", on: admin)
            let connection = try await connect(database)
            do {
                for sql in PostgresPlanWorkload.setup { try await rows(sql, on: connection) }
                try await body(connection)
            } catch {
                failure = error
            }
            await connection.close()
        } catch {
            failure = error
        }
        _ = try? await rows("DROP DATABASE IF EXISTS \(database) WITH (FORCE)", on: admin)
        await admin.close()
        if let failure { throw failure }
    }

    @discardableResult
    private func rows(_ sql: String, on connection: any DriverConnection) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    /// The document for `statement`. A measured statement runs, so whatever
    /// it writes is rolled back.
    private func document(
        _ kind: PlanKind, of statement: PostgresPlanWorkload.Statement, on connection: any DriverConnection
    ) async throws -> String {
        let steps = try PostgresDriver.dialect.planSteps(
            for: PlanRequest(statement: statement.sql, kind: kind, detail: .structured)
        )
        try await rows("BEGIN", on: connection)
        for setting in ["SET max_parallel_workers_per_gather = 0"] + statement.settings {
            try await rows(setting.replacingOccurrences(of: "SET ", with: "SET LOCAL "), on: connection)
        }
        let answer = try await rows(steps.plan, on: connection)
        try await rows("ROLLBACK", on: connection)
        #expect(answer.count == 1)
        guard case .json(let text)? = answer.first?.first else {
            Issue.record("\(statement.name): \(String(describing: answer.first?.first))")
            return ""
        }
        return text
    }

    @Test(arguments: TestServer.postgresFamily)
    func workload(server: TestServer) async throws {
        try await withWorkload(on: server) { connection in
            let version = try await rows("SHOW server_version", on: connection).first?.first?.displayString ?? ""
            let folder = "postgres" + version.prefix { $0.isNumber }
            for statement in PostgresPlanWorkload.statements {
                let fixture = PostgresPlanFixture(
                    version: "PostgreSQL \(version)",
                    estimated: try await document(.estimated, of: statement, on: connection),
                    measured: try await document(.actual, of: statement, on: connection)
                )
                if Self.records { try fixture.write(statement.name, folder, statement: statement.sql) }
                // The recorded documents are of two versions; this holds for
                // the one that answers here.
                let graph = try PostgresPlanReader.graph(of: PostgresPlanFixture.raw(fixture.estimated))
                #expect(!graph.steps.isEmpty && graph.steps.allSatisfy { $0.operation != .unknown }, "\(statement.name)")
                if let slowStep = statement.slowStep {
                    let weights = try #require(graph.weights.weights)
                    #expect(graph.steps[weights.heaviest].testName == slowStep, "\(statement.name)")
                }
            }
        }
    }
}
