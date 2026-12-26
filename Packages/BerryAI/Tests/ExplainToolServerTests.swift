import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryAI
@testable import BerryCore

@MainActor
private final class ApprovesEveryCard: AIApprovalGate {
    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool { true }
}

/// A session, a second one that sees committed rows only, and a table
/// `(id, hits)` holding the row `(1, 0)`.
@MainActor
private struct ExplainServerFixture {
    let session: Session
    let observer: Session
    let table: String
    let readOnly = ReadOnlyConnections()
    let plans = PlanRouter()

    @discardableResult
    func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    /// The saved rows, `id:hits` each.
    func saved() async throws -> [String] {
        try await rows("SELECT id, hits FROM \(table) ORDER BY id", on: observer)
            .map { row in row.map { $0.displayString ?? "NULL" }.joined(separator: ":") }
    }

    /// What `explain_query` with `analyze` answers for `statement`.
    func explainAnalyze(_ statement: String) async throws -> (status: String, answer: [String: Any], json: String) {
        let router = ReadOnlyRouter(connections: readOnly, transactionIsActive: { false })
        let executor = QueryToolExecutor(
            session: session, gate: ApprovesEveryCard(), onPropose: { _, _ in },
            activeTabStatements: { _ in [statement] }, readOnlyRoute: { await router.route(for: $0) },
            planRouter: { plans }
        )
        let outcome = await executor.execute(AIToolCall(id: "c", name: "explain_query", args: ["analyze": "true"]))
        let json = outcome.resultJSON ?? "{}"
        let answer = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        return (outcome.status, answer ?? [:], json)
    }

    static func with(
        _ server: TestServer, driver: any DatabaseDriver.Type, _ body: (ExplainServerFixture) async throws -> Void
    ) async throws {
        DriverRegistry.register(driver)
        let config = ConnectionConfig(
            driver: driver.id, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let observer: Session
        do {
            observer = try await manager.open(config)
        } catch {
            await manager.close(session.id)
            throw error
        }
        let table = "berry_explain_\(UUID().uuidString.prefix(8).lowercased())"
        let fixture = ExplainServerFixture(session: session, observer: observer, table: table)
        var failure: (any Error)?
        do {
            try await fixture.rows("CREATE TABLE \(table) (id INT PRIMARY KEY, hits INT NOT NULL)", on: session)
            try await fixture.rows("INSERT INTO \(table) VALUES (1, 0)", on: session)
            try await body(fixture)
        } catch {
            failure = error
        }
        await fixture.readOnly.close(sessionID: session.id)
        await fixture.plans.closeAll()
        _ = try? await fixture.rows("ROLLBACK", on: session)
        _ = try? await fixture.rows("DROP TABLE IF EXISTS \(table)", on: session)
        await manager.close(observer.id)
        await manager.close(session.id)
        if let failure { throw failure }
    }
}

/// PostgreSQL runs every write that `EXPLAIN ANALYZE` measures
/// (https://www.postgresql.org/docs/current/sql-explain.html).
@MainActor
@Suite("AI explain on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresExplainToolTests {
    @Test(arguments: TestServer.postgresFamily)
    func analyzingAWriteChangesNothing(server: TestServer) async throws {
        try await ExplainServerFixture.with(server, driver: PostgresDriver.self) { fixture in
            for sql in [
                "UPDATE \(fixture.table) SET hits = hits + 1 WHERE id = 1",
                "INSERT INTO \(fixture.table) VALUES (2, 0)",
                "DELETE FROM \(fixture.table) WHERE id = 1",
                "WITH gone AS (DELETE FROM \(fixture.table) WHERE id = 1 RETURNING id) SELECT * FROM gone",
            ] {
                let (status, answer, json) = try await fixture.explainAnalyze(sql)

                #expect(status == "ok", "\(sql): \(json)")
                #expect(answer["plan"] != nil)
                #expect(answer["analyze_refused"] != nil)
                #expect(!json.contains("actual time"))
                #expect(try await fixture.saved() == ["1:0"], "\(sql)")
            }
        }
    }

    /// The server reads each prefix as an option of the EXPLAIN before it,
    /// which would run the UPDATE.
    @Test(arguments: TestServer.postgresFamily)
    func anExplainOptionInTheTextRunsNothing(server: TestServer) async throws {
        try await ExplainServerFixture.with(server, driver: PostgresDriver.self) { fixture in
            let update = "UPDATE \(fixture.table) SET hits = hits + 1 WHERE id = 1"
            for prefix in ["ANALYZE", "(ANALYZE)", #"("analyze")"#] {
                #expect(try await fixture.explainAnalyze("\(prefix) \(update)").status == "error")
                #expect(try await fixture.saved() == ["1:0"], "\(prefix)")
            }
            // What the tool must never send: the quoted option runs it too.
            try await fixture.rows(#"EXPLAIN ("analyze") "# + update, on: fixture.session)
            #expect(try await fixture.saved() == ["1:1"])
        }
    }

    /// The server computes the parameters of an EXECUTE to plan it, without
    /// ANALYZE too, so a function called there runs.
    @Test(arguments: TestServer.postgresFamily)
    func aParameterOfAPreparedStatementRunsNothing(server: TestServer) async throws {
        try await ExplainServerFixture.with(server, driver: PostgresDriver.self) { fixture in
            let session = fixture.session
            try await fixture.rows("CREATE TEMP SEQUENCE berry_parameter", on: session)
            try await fixture.rows("PREPARE berry_saved(bigint) AS SELECT $1", on: session)
            func advanced() async throws -> [[BerryValue]] {
                try await fixture.rows("SELECT is_called FROM berry_parameter", on: session)
            }
            let call = "EXECUTE berry_saved(nextval('berry_parameter'))"

            #expect(try await fixture.explainAnalyze(call).status == "error")
            #expect(try await advanced() == [[.bool(false)]])
            // Only the session's own connection knows the prepared statement.
            #expect(try await fixture.explainAnalyze("EXECUTE berry_saved(1)").status == "error")

            // What the tool must never send: a plain EXPLAIN calls it.
            try await fixture.rows("EXPLAIN \(call)", on: session)
            #expect(try await advanced() == [[.bool(true)]])
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aReadIsStillMeasured(server: TestServer) async throws {
        try await ExplainServerFixture.with(server, driver: PostgresDriver.self) { fixture in
            let (status, answer, json) = try await fixture.explainAnalyze("SELECT * FROM \(fixture.table)")

            #expect(status == "ok", "\(json)")
            #expect(answer["analyze_refused"] == nil)
            #expect(json.contains("actual time"))
        }
    }

    /// The user's COMMIT saves what the user wrote and nothing of the
    /// explained statements, one of which the server cannot plan.
    @Test(arguments: TestServer.postgresFamily)
    func theUsersTransactionIsLeftAsItWas(server: TestServer) async throws {
        try await ExplainServerFixture.with(server, driver: PostgresDriver.self) { fixture in
            try await fixture.rows("BEGIN", on: fixture.session)
            try await fixture.rows("INSERT INTO \(fixture.table) VALUES (2, 0)", on: fixture.session)

            let write = try await fixture.explainAnalyze("UPDATE \(fixture.table) SET hits = hits + 1 WHERE id = 1")
            let read = try await fixture.explainAnalyze("SELECT * FROM \(fixture.table)")
            let missing = try await fixture.explainAnalyze("SELECT * FROM berry_missing")

            #expect(write.status == "ok" && write.answer["analyze_refused"] != nil, "\(write.json)")
            #expect(read.status == "ok" && read.answer["analyze_refused"] != nil, "\(read.json)")
            #expect(!read.json.contains("actual time"))
            #expect(write.answer["plan_scope"] != nil && read.answer["plan_scope"] != nil)
            #expect(missing.status == "error")
            #expect(try await fixture.saved() == ["1:0"])
            try await fixture.rows("COMMIT", on: fixture.session)
            #expect(try await fixture.saved() == ["1:0", "2:0"])
        }
    }
}

/// MySQL measures a multiple-table UPDATE or DELETE under `EXPLAIN ANALYZE`
/// (https://dev.mysql.com/doc/refman/8.4/en/explain.html#explain-analyze)
/// but left the rows as they were on 8.4.13 and 9.7.4, so what shows here
/// that nothing was measured is the refusal in the answer. MariaDB has no
/// such form, and gets the plain EXPLAIN like MySQL.
@MainActor
@Suite("AI explain on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLExplainToolTests {
    private func multipleTableUpdate(_ table: String) -> String {
        "UPDATE \(table) a JOIN \(table) b ON a.id = b.id SET a.hits = a.hits + 1 WHERE b.id = 1"
    }

    @Test(arguments: TestServer.mysqlFamily)
    func analyzingAWriteChangesNothing(server: TestServer) async throws {
        try await ExplainServerFixture.with(server, driver: MySQLDriver.self) { fixture in
            for sql in [
                multipleTableUpdate(fixture.table),
                "INSERT INTO \(fixture.table) VALUES (2, 0)",
                "DELETE FROM \(fixture.table) WHERE id = 1",
            ] {
                let (status, answer, json) = try await fixture.explainAnalyze(sql)

                #expect(status == "ok", "\(sql): \(json)")
                #expect(answer["analyze_refused"] != nil)
                #expect(try await fixture.saved() == ["1:0"], "\(sql)")
            }
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theUsersTransactionIsLeftAsItWas(server: TestServer) async throws {
        for begin in ["START TRANSACTION", "SET autocommit = 0"] {
            try await ExplainServerFixture.with(server, driver: MySQLDriver.self) { fixture in
                try await fixture.rows(begin, on: fixture.session)
                try await fixture.rows("INSERT INTO \(fixture.table) VALUES (2, 0)", on: fixture.session)

                let write = try await fixture.explainAnalyze(multipleTableUpdate(fixture.table))
                let read = try await fixture.explainAnalyze("SELECT * FROM \(fixture.table)")

                #expect(write.status == "ok" && write.answer["analyze_refused"] != nil, "\(begin): \(write.json)")
                #expect(read.status == "ok" && read.answer["analyze_refused"] != nil, "\(begin): \(read.json)")
                #expect(write.answer["plan_scope"] != nil && read.answer["plan_scope"] != nil, "\(begin)")
                #expect(try await fixture.saved() == ["1:0"], "\(begin)")
                try await fixture.rows("COMMIT", on: fixture.session)
                #expect(try await fixture.saved() == ["1:0", "2:0"], "\(begin)")
            }
        }
    }
}
