import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

private let measuringServers = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// Statements that real servers run, measure and roll back.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Statement measurement on servers", .serialized, .enabled(if: !measuringServers.isEmpty))
struct StatementMeasurementServerTests {
    private struct Approves: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }
    }

    private struct Place {
        let session: Session
        /// A table with ten rows, and one that joins it.
        let table: String
        var other: String { table + "_o" }

        /// A change of all rows that every engine measures.
        var write: String {
            session.config.driver == .mysql
                ? "UPDATE \(table) t JOIN \(other) o ON o.id = t.id SET t.amount = t.amount + 1"
                : "UPDATE \(table) SET amount = amount + 1"
        }
    }

    private func withPlace(on server: TestServer, _ body: (Place) async throws -> Void) async throws {
        let isPostgres = TestServer.postgresFamily.contains { $0.label == server.label }
        let isMySQL = TestServer.mysqlFamily.contains { $0.label == server.label }
        let driver: any DatabaseDriver.Type = isPostgres ? PostgresDriver.self : isMySQL ? MySQLDriver.self : SQLServerDriver.self
        DriverRegistry.register(driver)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver.id, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let place = Place(session: session, table: "berry_measure_\(UUID().uuidString.prefix(8).lowercased())")
        var failure: (any Error)?
        do {
            for name in [place.table, place.other] {
                try await run("CREATE TABLE \(name) (id INT PRIMARY KEY, amount INT NOT NULL)", on: session)
                try await run("INSERT INTO \(name) VALUES \((1...10).map { "(\($0), 5)" }.joined(separator: ", "))", on: session)
            }
            try await body(place)
        } catch {
            failure = error
        }
        _ = try? await run(session.dialect.transactions.rollback ?? "ROLLBACK", on: session)
        for name in [place.table, place.other] { _ = try? await run("DROP TABLE \(name)", on: session) }
        await manager.close(session.id)
        SessionStateTracker.shared.forget(sessionID: session.id)
        if let failure { throw failure }
    }

    @discardableResult
    private func run(_ sql: String, on session: Session) async throws -> [[String]] {
        try await rows(sql, on: session.connection).map { $0.map { $0.displayString ?? "" } }
    }

    private func sum(_ place: Place) async throws -> String? {
        try await run("SELECT SUM(amount) FROM \(place.table)", on: place.session).first?.first
    }

    private func measure(
        _ statement: String, on session: Session, limit: Duration = StatementMeasurement.defaultLimit,
        stop: MeasurementStop = MeasurementStop()
    ) async throws -> PlanGraph {
        let measurement = try await StatementMeasurement.prepare(statement, on: session)
        let authorization = try #require(await measurement.authorize(on: session, presenter: Approves()))
        let measured = try await measurement.run(on: session, limit: limit, authorization: authorization, stop: stop)
        #expect(measured.unconfirmed == nil)
        let plan = measured.plan
        let reading = PlanReader.read(plan, statement: statement, objects: [], driver: session.config.driver)
        guard case .plan(let graph, _)? = reading else {
            Issue.record("\(String(describing: reading))")
            throw CocoaError(.fileReadCorruptFile)
        }
        return graph
    }

    @Test(arguments: measuringServers)
    func aMeasuredWriteLeavesTheRowsAsTheyWere(server: TestServer) async throws {
        try await withPlace(on: server) { place in
            let graph = try await measure(place.write, on: place.session)
            #expect(graph.kind == .actual)
            #expect(graph.steps.contains { ($0.measured?.rows ?? 0) == 10 })
            #expect(try await sum(place) == "50")

            let read = try await measure("SELECT * FROM \(place.table) WHERE amount > 1", on: place.session)
            #expect(read.kind == .actual && read.steps.contains { $0.measured?.rows == 10 })
            if place.session.config.driver != .mysql {
                for write in ["INSERT INTO \(place.table) VALUES (11, 5)", "DELETE FROM \(place.table)"] {
                    #expect(try await measure(write, on: place.session).kind == .actual, "\(write)")
                }
                #expect(try await sum(place) == "50")
            }
        }
    }

    /// The error of the statement is what the user is told, and nothing of it
    /// is left, also where the server ended the transaction with the error.
    @Test(arguments: measuringServers)
    func aWriteThatFailsReportsItsOwnError(server: TestServer) async throws {
        try await withPlace(on: server) { place in
            let (failing, message) = switch place.session.config.driver {
            case .sqlserver: ("UPDATE \(place.table) SET amount = CONVERT(int, 'x' + CONVERT(varchar(9), id))", "Conversion failed")
            case .postgres: ("UPDATE \(place.table) SET amount = 1 / (id - 10)", "division by zero")
            default: ("UPDATE \(place.table) t JOIN \(place.other) o ON o.id = t.id SET t.id = 1", "Duplicate entry")
            }
            // MySQL answers with a plan and drops the error, for which SHOW
            // WARNINGS has nothing either (observed on 8.4.13).
            if place.session.config.driver == .mysql,
               try await run("SELECT VERSION()", on: place.session).first?.first?.contains("MariaDB") == false {
                _ = try await measure(failing, on: place.session)
                let left = try await sum(place)
                #expect(left == "50")
                return
            }
            let error = await #expect(throws: DriverError.self) { try await measure(failing, on: place.session) }
            #expect(error.map { QueryFailure($0).message.contains(message) } == true, "\(String(describing: error))")
            let left = try await sum(place)
            #expect(left == "50")
        }
    }

    /// Error 3609 comes whichever way the trigger ended the transaction.
    @Test(arguments: TestServer.sqlServerFamily)
    func aTriggerThatEndsTheTransactionIsToldApart(server: TestServer) async throws {
        try await withPlace(on: server) { place in
            func trigger(_ body: String) async throws {
                try await run(
                    "CREATE OR ALTER TRIGGER \(place.table)_tr ON \(place.table) AFTER UPDATE AS BEGIN \(body) END", on: place.session
                )
            }
            try await trigger("ROLLBACK")
            let error = await #expect(throws: DriverError.self) { try await measure(place.write, on: place.session) }
            #expect(error.map { QueryFailure($0).message.contains("trigger") } == true, "\(String(describing: error))")
            #expect(try await sum(place) == "50")
            try await trigger("COMMIT")
            let ended = await #expect(throws: MeasurementEnded.self) { try await measure(place.write, on: place.session) }
            guard case .notUndone(.committed, _?)? = ended else {
                Issue.record("\(String(describing: ended))")
                return
            }
            #expect(try await sum(place) == "60")
        }
    }

    /// The statement waits for a lock that another transaction keeps, so it
    /// cannot end by itself.
    @Test(arguments: measuringServers)
    func theLimitAndStopEndAStatementThatWaits(server: TestServer) async throws {
        try await withPlace(on: server) { place in
            let transactions = place.session.dialect.transactions
            try await run(transactions.begin ?? "BEGIN", on: place.session)
            try await run("UPDATE \(place.table) SET amount = 6 WHERE id = 1", on: place.session)
            await #expect(throws: MeasurementEnded.timeLimit(.seconds(2))) {
                try await measure(place.write, on: place.session, limit: .seconds(2))
            }

            let stop = MeasurementStop(), session = place.session, write = place.write
            let running = Task { try await measure(write, on: session, stop: stop) }
            try await until {
                await OwnServerSessions.shared.roles(sessionID: session.id, profileID: nil).values.contains(.plan)
            }
            stop.stop()
            await #expect(throws: MeasurementEnded.stopped) { _ = try await running.value }

            // Nothing of either is left that would change a row now.
            try await run(transactions.rollback ?? "ROLLBACK", on: place.session)
            #expect(try await sum(place) == "50")
        }
    }

    /// MySQL answers with the plan of what ran before the limit of the
    /// server. MariaDB calls its limit otherwise.
    @Test(arguments: TestServer.mysqlFamily)
    func thePlanOfAnInterruptedReadIsNone(server: TestServer) async throws {
        try await withPlace(on: server) { place in
            guard try await run("SELECT VERSION()", on: place.session).first?.first?.contains("MariaDB") == false else { return }
            // Ten thousand million rows.
            let tables = (0..<10).map { "\(place.table) t\($0)" }.joined(separator: ", ")
            let read = "SELECT /*+ MAX_EXECUTION_TIME(100) */ SUM(t0.amount * t9.id) FROM \(tables)"
            let error = await #expect(throws: DriverError.self) { try await measure(read, on: place.session) }
            guard case .queryFailed(_, 1317, _)? = error else {
                Issue.record("\(String(describing: error))")
                return
            }
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aTableWithoutTransactionsIsRefused(server: TestServer) async throws {
        try await withPlace(on: server) { place in
            let name = place.table + "_m"
            try await run("CREATE TABLE \(name) (id INT PRIMARY KEY, amount INT) ENGINE=MyISAM", on: place.session)
            let write = "UPDATE \(name) m JOIN \(place.other) o ON o.id = m.id SET m.amount = 1"
            await #expect(throws: MeasurementRefused.tableWithoutTransactions(name)) {
                try await measure(write, on: place.session)
            }
            try await run("DROP TABLE \(name)", on: place.session)
        }
    }
}
