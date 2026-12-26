import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Values that go to a real server apart from the statement, through the call
/// the editor makes.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Statement parameters on a server", .serialized, .timeLimit(.minutes(10)))
struct StatementParameterServerTests {
    enum Engine: String, CaseIterable, CustomTestStringConvertible {
        case postgres, mysql, mariadb, sqlserver, libsql

        var testDescription: String { rawValue }

        var driver: DriverID {
            switch self {
            case .postgres: .postgres
            case .mysql, .mariadb: .mysql
            case .sqlserver: .sqlserver
            case .libsql: .libsql
            }
        }

        var config: ConnectionConfig? {
            if self == .libsql {
                return LibSQLTestServer.libsql.map {
                    .libsql(host: "http://\($0.host):\($0.port)", port: $0.port, authToken: $0.authToken, tlsMode: .disable)
                }
            }
            let server = switch self {
            case .postgres: TestServer.postgres
            case .mysql: TestServer.mysql
            case .mariadb: TestServer.mariadb
            default: TestServer.sqlServer
            }
            return server.map {
                ConnectionConfig(
                    driver: driver, name: rawValue, host: $0.host, port: $0.port, username: $0.username,
                    password: $0.password, database: $0.database
                )
            }
        }

        static let available = allCases.filter { $0.config != nil }
    }

    private func withSession(_ engine: Engine, _ body: (Session) async throws -> Void) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        DriverRegistry.register(LibSQLDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(try #require(engine.config))
        var failure: (any Error)?
        do { try await body(session) } catch { failure = error }
        await manager.close(session.id)
        SessionStateTracker.shared.forget(sessionID: session.id)
        if let failure { throw failure }
    }

    @discardableResult
    private func rows(_ sql: String, _ values: [TypedParameter] = [], on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false, parameters: values) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func value(_ name: String, _ type: ParameterType, _ text: String?) throws -> TypedParameter {
        TypedParameter(name: name, type: type, value: try ParameterInput(type: type, text: text, isNull: text == nil).value(for: .postgres))
    }

    /// What the statement says about the value, as the first column of its
    /// only row.
    private func answer(_ sql: String, _ values: [TypedParameter], on session: Session) async throws -> String? {
        try await rows(sql, values, on: session).first?.first?.displayString
    }

    @Test(arguments: Engine.available)
    func aTextIsFoundAsItWasTyped(engine: Engine) async throws {
        try await withSession(engine) { session in
            let table = "berry_p_\(UUID().uuidString.prefix(8).lowercased())"
            let type = engine == .sqlserver ? "NVARCHAR(MAX)" : engine.driver == .mysql ? "LONGTEXT CHARACTER SET utf8mb4" : "TEXT"
            try await rows("CREATE TABLE \(table) (id INT, body \(type))", on: session)
            var failure: (any Error)?
            do {
                let long = String(repeating: "đ", count: 5000)
                let texts: [String?] = ["O'Brien; --", "Đà Nẵng 🌊", "a\\' OR 1=1 -- ", "", nil, long, "line\nline"]
                for (id, text) in texts.enumerated() {
                    try await rows(
                        "INSERT INTO \(table) (id, body) VALUES (:id, :body)",
                        [value(":id", .integer, String(id)), value(":body", .text, text)], on: session
                    )
                }
                for (id, text) in texts.enumerated() {
                    guard let text else { continue }
                    let found = try await rows(
                        "SELECT id, body FROM \(table) WHERE body = :body AND id = :id AND body = :body",
                        [value(":body", .text, text), value(":id", .integer, String(id))], on: session
                    )
                    #expect(found.count == 1, "\(id)")
                    #expect(found.first?.last?.displayString == text, "\(id)")
                }
                #expect(try await rows("SELECT id FROM \(table) WHERE body IS NULL", on: session).count == 1)
                #expect(try await rows("SELECT id FROM \(table)", on: session).count == texts.count)
            } catch {
                failure = error
            }
            try await rows("DROP TABLE \(table)", on: session)
            if let failure { throw failure }
        }
    }

    @Test(arguments: Engine.available)
    func eachTypeIsComparedAsItsType(engine: Engine) async throws {
        try await withSession(engine) { session async throws in
            let yes = "CASE WHEN "
            #expect(try await answer("SELECT \(yes) 9 < :n THEN 'yes' ELSE 'no' END", [value(":n", .integer, "10")], on: session) == "yes")
            let decimal = engine == .libsql ? "9.5" : "CAST(9.5 AS DECIMAL(10,2))"
            #expect(try await answer("SELECT \(yes) \(decimal) < :n THEN 'yes' ELSE 'no' END", [value(":n", .decimal, "10.25")], on: session) == "yes")
            let day = engine == .libsql ? "'2026-01-01'" : "CAST('2026-01-01' AS DATE)"
            #expect(try await answer("SELECT \(yes) \(day) < :d THEN 'yes' ELSE 'no' END", [value(":d", .date, "2026-01-02")], on: session) == "yes")
            let time = switch engine {
            case .libsql: "'2026-01-01 10:00:00'"
            case .postgres: "TIMESTAMP '2026-01-01 10:00:00'"
            case .sqlserver: "CAST('2026-01-01 10:00:00' AS DATETIME2)"
            default: "CAST('2026-01-01 10:00:00' AS DATETIME)"
            }
            #expect(try await answer(
                "SELECT \(yes) \(time) < :t THEN 'yes' ELSE 'no' END", [value(":t", .timestamp, "2026-01-01 10:00:01")], on: session
            ) == "yes")
            let flag = engine == .postgres ? ":b" : ":b = 1"
            #expect(try await answer("SELECT \(yes) \(flag) THEN 'yes' ELSE 'no' END", [value(":b", .boolean, "true")], on: session) == "yes")
        }
    }

    @Test(arguments: Engine.available)
    func aStatementWithValuesHasAPlan(engine: Engine) async throws {
        try await withSession(engine) { session in
            let table = "berry_q_\(UUID().uuidString.prefix(8).lowercased())"
            try await rows("CREATE TABLE \(table) (id INT PRIMARY KEY, name VARCHAR(40))", on: session)
            var failure: (any Error)?
            do {
                var steps = try QueryService.planSteps(
                    for: "SELECT * FROM \(table) WHERE name = :name AND id > :id", detail: .structured, on: session
                )
                steps.binding = try [value(":name", .text, "O'Brien"), value(":id", .integer, "1")]
                let plan = try await QueryService.capturePlan(steps, on: session)
                let text = plan.rows.flatMap { $0 }.compactMap(\.displayString).joined(separator: "\n")
                #expect(text.contains(table), "\(text.prefix(800))")
                #expect(try await rows("SELECT * FROM \(table)", on: session).isEmpty)
                if engine != .sqlserver {
                    let typed = try await rows("EXPLAIN SELECT * FROM \(table) WHERE id = :id", [value(":id", .integer, "1")], on: session)
                    #expect(!typed.isEmpty)
                }
            } catch {
                failure = error
            }
            try await rows("DROP TABLE \(table)", on: session)
            if let failure { throw failure }
        }
    }

    /// Each value has a plan of its own, and none of them runs the statement.
    @Test(.enabled(if: TestServer.sqlServer != nil))
    func sqlServerEstimatesForTheValues() async throws {
        try await withSession(.sqlserver) { session in
            let table = "berry_v_\(UUID().uuidString.prefix(8).lowercased())"
            try await rows("CREATE TABLE \(table) (id INT IDENTITY PRIMARY KEY, city NVARCHAR(40) NOT NULL)", on: session)
            var failure: (any Error)?
            do {
                try await rows(
                    "INSERT INTO \(table) (city) SELECT CASE WHEN n = 1 THEN N'Rarely' ELSE N'Mostly' END"
                        + " FROM (SELECT TOP 2000 ROW_NUMBER() OVER (ORDER BY a.object_id) AS n FROM sys.all_objects a CROSS JOIN sys.all_objects b) v",
                    on: session
                )
                var estimates: [Double] = []
                for city in ["Mostly", "Rarely", "Mostly"] {
                    for statement in ["SELECT * FROM \(table) WHERE city = :city", "DELETE FROM \(table) WHERE city = :city"] {
                        var steps = try QueryService.planSteps(for: statement, detail: .structured, on: session)
                        steps.binding = try [value(":city", .text, city)]
                        let plan = try await QueryService.capturePlan(steps, on: session)
                        #expect(!plan.leavesOutValues, "\(statement)")
                        let text = plan.rows.first?.first?.displayString ?? ""
                        #expect(text.contains("ParameterCompiledValue") && text.contains(city), "\(text.prefix(2000))")
                        #expect(!text.contains("dm_exec_requests"))
                        guard statement.hasPrefix("SELECT"),
                              case .plan(let graph, _)? = PlanReader.read(plan, statement: statement, objects: [], driver: .sqlserver)
                        else { continue }
                        estimates.append(graph.steps.first?.estimate?.rows ?? -1)
                    }
                }
                #expect(estimates.count == 3)
                if estimates.count == 3 { #expect(estimates[0] > 1000 && estimates[1] < 100 && estimates[2] > 1000, "\(estimates)") }
                #expect(try await answer("SELECT COUNT(*) FROM \(table)", [], on: session) == "2000")
            } catch {
                failure = error
            }
            try await rows("DROP TABLE \(table)", on: session)
            if let failure { throw failure }
        }
    }

    /// A filter that a NULL turns off.
    @Test(arguments: Engine.available)
    func aFilterCanBeLeftOut(engine: Engine) async throws {
        try await withSession(engine) { session in
            let sql = "SELECT count(*) FROM (SELECT 'a' AS city, 1 AS id UNION ALL SELECT 'b', 2) v"
                + " WHERE (:city IS NULL OR city = :city) AND (:id IS NOT NULL AND id >= :id)"
            for (city, count) in [("a", "1"), (nil, "2")] as [(String?, String)] {
                let values = try [value(":city", .text, city), value(":id", .integer, "1")]
                #expect(try await answer(sql, values, on: session) == count, "\(city ?? "NULL")")
            }
        }
    }

    /// The question for NULL can be written in several ways, and PostgreSQL
    /// finds no type for the parameter in any of them.
    @Test(.enabled(if: TestServer.postgres != nil), arguments: [
        "(:city) IS NULL", ":city ISNULL", ":city /* none */ IS -- at all\n NULL", "NOT (:city) IS NOT NULL",
    ])
    func postgresTakesEveryFormOfAFilterLeftOut(question: String) async throws {
        try await withSession(.postgres) { session async throws in
            let sql = "SELECT count(*) FROM (SELECT 'a' AS city UNION ALL SELECT 'b') v WHERE \(question) OR city = :city"
            for (city, count) in [("a", "1"), (nil, "2")] as [(String?, String)] {
                let values = try [value(":city", .text, city)]
                #expect(try await answer(sql, values, on: session) == count, "\(city ?? "NULL")")
            }
        }
    }

    /// The type of the field counts, not the one the server would guess.
    @Test(.enabled(if: TestServer.postgres != nil))
    func postgresTakesTheTypeOfTheField() async throws {
        try await withSession(.postgres) { session async throws in
            let two = try [value(":a", .integer, "3"), value(":b", .integer, "3000000000")]
            #expect(try await answer("SELECT :a + :b", two, on: session) == "3000000003")
            let half = try [value(":n", .decimal, "11.5")]
            #expect(try await answer("SELECT count(*) FROM (SELECT 12 AS x) v WHERE x > :n", half, on: session) == "1")
            let one = try [value(":n", .integer, "1")]
            #expect(try await answer("SELECT (date '2026-01-01' + :n)::text", one, on: session) == "2026-01-02")
            #expect(try await answer("SELECT left('abc', :n)", one, on: session) == "a")
            let yes = try [value(":b", .boolean, "true")]
            #expect(try await answer("SELECT pg_typeof(:b)::text", yes, on: session) == "boolean")
            // A text is still compared with a column of any type.
            let text = try [value(":id", .text, "12")]
            #expect(try await answer("SELECT count(*) FROM (SELECT 12 AS x) v WHERE :id IS NULL OR x = :id", text, on: session) == "1")
        }
    }

    @Test(.enabled(if: TestServer.postgres != nil))
    func aPreparedStatementOfPostgresRunsAsWritten() async throws {
        try await withSession(.postgres) { session async throws in
            try await rows("PREPARE berry_next (int) AS SELECT $1 + 1", on: session)
            #expect(try await answer("EXECUTE berry_next(5)", [], on: session) == "6")
            try await rows("DEALLOCATE berry_next", on: session)
        }
    }

    /// What the refusal of a temporary table is for, and what still works.
    @Test(.enabled(if: TestServer.sqlServer != nil))
    func aTemporaryTableEndsWithTheCallThatMadeIt() async throws {
        try await withSession(.sqlserver) { session async throws in
            let seven = try [value(":d", .integer, "7")]
            let refused = "DECLARE @x int = :d; SELECT @x AS a INTO #berry_t"
            await #expect(throws: StatementParameters.Refusal.temporaryTable) { try await rows(refused, seven, on: session) }

            let connection = try #require(session.connection as? any ParameterBinding)
            let sent = [TypedParameter(name: "@d", type: .integer, value: .int(7))]
            for make in ["SELECT @x AS a INTO #berry_t", "CREATE TABLE #berry_t (a int); INSERT INTO #berry_t VALUES (@x)"] {
                for try await _ in connection.execute("DECLARE @x int = @d; \(make)", binding: sent, in: nil) {}
                await #expect(throws: DriverError.self, "\(make)") { try await rows("SELECT a FROM #berry_t", on: session) }
            }

            try await rows("CREATE TABLE #berry_t (a int)", on: session)
            try await rows("INSERT INTO #berry_t VALUES (:d)", seven, on: session)
            #expect(try await answer("SELECT a FROM #berry_t", [], on: session) == "7")

            let shared = "##berry_\(UUID().uuidString.prefix(8))"
            try await rows("SELECT :d AS a INTO \(shared)", seven, on: session)
            #expect(try await answer("SELECT a FROM \(shared)", [], on: session) == "7")
            try await rows("DROP TABLE \(shared)", on: session)
        }
    }

    /// The error is about the text that was written, and its place too.
    @Test(arguments: Engine.available)
    func anErrorLeavesTheConnectionUsable(engine: Engine) async throws {
        try await withSession(engine) { session async throws in
            await #expect(throws: DriverError.self) {
                try await rows("SELECT :a, berry_nope FROM berry_missing", [value(":a", .text, "x")], on: session)
            }
            #expect(try await answer("SELECT :a", [value(":a", .integer, "7")], on: session) == "7")
        }
    }
}
