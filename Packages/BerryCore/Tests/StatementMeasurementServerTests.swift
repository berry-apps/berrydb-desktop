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
        _ statement: String, binding: [TypedParameter] = [], on session: Session,
        limit: Duration = StatementMeasurement.defaultLimit, stop: MeasurementStop = MeasurementStop()
    ) async throws -> PlanGraph {
        let measurement = try await StatementMeasurement.prepare(statement, binding: binding, on: session)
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

    @Test(.enabled(if: !TestServer.sqlServerFamily.isEmpty), arguments: TestServer.sqlServerFamily)
    func sqlServerMeasuresWithTheValues(server: TestServer) async throws {
        try await withPlace(on: server) { place in
            for (id, count) in [(3, 3.0), (7, 7.0)] {
                let values = [TypedParameter(name: ":id", type: .integer, value: .int(Int64(id)))]
                let read = try await measure("SELECT * FROM \(place.table) WHERE id <= :id", binding: values, on: place.session)
                #expect(read.kind == .actual && read.steps.contains { $0.measured?.rows == count }, "\(id)")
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
            // MySQL does not come to the change, so there is no error.
            if place.session.config.driver == .mysql,
               try await run("SELECT VERSION()", on: place.session).first?.first?.contains("MariaDB") == false {
                _ = try await measure(failing, on: place.session)
                let left = try await sum(place)
                #expect(left == "50")
                return
            }
            let error = await #expect(throws: (any Error).self) { try await measure(failing, on: place.session) }
            // SQL Server ends the transaction with this error, as it does when
            // a trigger ended it.
            if case MeasurementEnded.notUndone(.endedEarly, let cause?)? = error, place.session.config.driver == .sqlserver {
                #expect(cause.contains(message))
            } else {
                #expect(error is DriverError && error.map { QueryFailure($0).message.contains(message) } == true, "\(String(describing: error))")
            }
            let left = try await sum(place)
            #expect(left == "50")
        }
    }

    /// What the tab says matches what is in the tables afterwards.
    @Test(arguments: TestServer.sqlServerFamily)
    func aTriggerThatEndsTheTransactionIsToldApart(server: TestServer) async throws {
        try await withPlace(on: server) { place in
            let audit = place.table + "_a"
            try await run("CREATE TABLE \(audit) (n INT)", on: place.session)
            let note = "INSERT INTO \(audit) VALUES (1);"
            for (body, expected, sum, notes) in [
                (note, nil, "50", "0"),
                ("BEGIN TRANSACTION; \(note)", nil, "50", "0"),
                ("ROLLBACK;", Unconfirmed.endedEarly, "50", "0"),
                ("ROLLBACK; \(note)", .endedEarly, "50", "1"),
                ("ROLLBACK; \(note) THROW 50001, 'no', 1;", .endedEarly, "50", "1"),
                ("ROLLBACK; \(note) BEGIN TRANSACTION;", .endedEarly, "50", "1"),
                ("COMMIT;", .committed, "60", "0"),
                ("COMMIT; BEGIN TRANSACTION; \(note)", .committed, "60", "0"),
            ] {
                try await run(
                    "CREATE OR ALTER TRIGGER \(place.table)_tr ON \(place.table) AFTER UPDATE AS BEGIN SET NOCOUNT ON; \(body) END",
                    on: place.session
                )
                #expect(try await unconfirmed(after: place.write, on: place.session) == expected, "\(body)")
                #expect(try await self.sum(place) == sum, "\(body)")
                #expect(try await run("SELECT COUNT(*) FROM \(audit)", on: place.session) == [[notes]], "\(body)")
                try await run("DROP TRIGGER \(place.table)_tr", on: place.session)
                try await run("UPDATE \(place.table) SET amount = 5", on: place.session)
                try await run("DELETE FROM \(audit)", on: place.session)
            }
            try await run("DROP TABLE \(audit)", on: place.session)
        }
    }

    /// Nil also for a write that ended with an error of its own.
    private func unconfirmed(after statement: String, on session: Session) async throws -> Unconfirmed? {
        let measurement = try await StatementMeasurement.prepare(statement, on: session)
        let authorization = try #require(await measurement.authorize(on: session, presenter: Approves()))
        do {
            return try await measurement.run(on: session, authorization: authorization).unconfirmed
        } catch MeasurementEnded.notUndone(let unconfirmed, _) {
            return unconfirmed
        }
    }

    /// A trigger of a table with transactions writes to one without.
    @Test(arguments: TestServer.mysqlFamily)
    func whatATriggerKeepsAfterTheRollbackIsSaid(server: TestServer) async throws {
        try await withPlace(on: server) { place in
            let audit = place.table + "_a"
            try await run("CREATE TABLE \(audit) (n INT) ENGINE=MyISAM", on: place.session)
            try await run(
                "CREATE TRIGGER \(place.table)_tr AFTER UPDATE ON \(place.table) FOR EACH ROW INSERT INTO \(audit) VALUES (1)",
                on: place.session
            )
            let verdict: Unconfirmed?
            do {
                verdict = try await unconfirmed(after: place.write, on: place.session)
            } catch DriverError.queryFailed(_, 1785, _) {
                // A server that enforces GTID consistency refuses the
                // statement when it is measured, so nothing can stay.
                #expect(try await sum(place) == "50")
                #expect(try await run("SELECT COUNT(*) FROM \(audit)", on: place.session) == [["0"]])
                try await run("DROP TABLE \(audit)", on: place.session)
                return
            }
            let isMariaDB = try await run("SELECT VERSION()", on: place.session).first?.first?.contains("MariaDB") == true
            if isMariaDB {
                guard case .partly(let message)? = verdict, !message.isEmpty else {
                    Issue.record("\(String(describing: verdict))")
                    return
                }
            } else {
                // The trigger is not fired. A change that is carried out shows
                // that the server warns all the same.
                #expect(verdict == nil)
                try await run("BEGIN", on: place.session)
                try await run(place.write, on: place.session)
                try await run("ROLLBACK", on: place.session)
                #expect(try await run("SHOW WARNINGS", on: place.session).contains { $0.contains("1196") })
            }
            #expect(try await sum(place) == "50")
            #expect(try await run("SELECT COUNT(*) FROM \(audit)", on: place.session) == [["10"]])
            try await run("DROP TABLE \(audit)", on: place.session)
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
            // The server has it then, and the lock keeps it there.
            try await until { stop.run.wasSent }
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
