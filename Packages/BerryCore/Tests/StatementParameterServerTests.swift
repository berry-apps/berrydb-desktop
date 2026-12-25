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
@Suite("Statement parameters on a server", .serialized, .timeLimit(.minutes(3)))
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
