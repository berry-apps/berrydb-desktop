import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Synchronization
import Testing

@testable import BerryCore

/// Which statements are measured, and how a run ends, on connections that
/// record what they are sent.
@Suite("Statement measurement")
struct StatementMeasurementTests {
    /// Hands out one recorded connection, by the name of the configuration.
    private struct Driver: DatabaseDriver {
        static let id = DriverID.postgres
        static let displayName = "Recorded"
        static let capabilities = Capabilities()
        static let dialect: any SQLDialect = PostgresDialect()
        static let connections = Mutex<[String: RecordedConnection]>([:])
        static let opened = Mutex<Set<String>>([])

        func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
            _ = Self.opened.withLock { $0.insert(config.name) }
            guard let connection = Self.connections.withLock({ $0[config.name] }) else {
                throw DriverError.connectionFailed("no connection")
            }
            return connection
        }
    }

    private struct Answers: WritePrompter {
        let isApproved: Bool
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            guard isApproved else { return .declined }
            return .approved(typed: prompt.expectedTypedName)
        }
    }

    private static let plan = RecordedConnection.Reply.rows("EXPLAIN", columns: ["QUERY PLAN"], rows: [[.json("[]")]])
    private static let write = "DELETE FROM t WHERE id = 1"

    private func session(
        _ driver: DriverID = .postgres, isProduction: Bool = false, own: RecordedConnection? = nil,
        main: RecordedConnection = RecordedConnection(matching: .contains)
    ) -> Session {
        let name = UUID().uuidString
        if let own { Driver.connections.withLock { $0[name] = own } }
        let dialect: any SQLDialect = switch driver {
        case .mysql: MySQLDialect()
        case .sqlserver: SQLServerDialect()
        default: PostgresDialect()
        }
        return Session(
            id: UUID(), profileID: nil, isProduction: isProduction, config: ConnectionConfig(driver: driver, name: name),
            connection: main, capabilities: Capabilities(transactions: true, explain: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    private func measure(
        _ statement: String, on session: Session, limit: Duration = .seconds(3_600), patience: Duration = .seconds(3_600),
        stop: MeasurementStop = MeasurementStop()
    ) async throws -> RawPlan {
        let measurement = try await StatementMeasurement.prepare(statement, on: session)
        let authorization = try #require(await measurement.authorize(on: session, presenter: Answers(isApproved: true)))
        return try await measurement.run(
            on: session, limit: limit, patience: patience, authorization: authorization, stop: stop,
            driverType: { _ in Driver.self }
        )
    }

    // MARK: What is measured

    @Test func whatIsAWrite() throws {
        for driver in [DriverID.postgres, .mysql, .sqlserver] {
            #expect(try !StatementMeasurement.check("SELECT * FROM t WHERE id = 1;", driver: driver))
            #expect(try !StatementMeasurement.check("WITH a AS (SELECT 1 AS n) SELECT n FROM a", driver: driver))
            for write in [Self.write, "UPDATE t SET a = 1", "INSERT INTO t (id) VALUES (1)"] {
                #expect(try StatementMeasurement.check(write, driver: driver), "\(write)")
            }
        }
        #expect(try StatementMeasurement.check("WITH a AS (DELETE FROM t RETURNING *) SELECT * FROM a", driver: .postgres))
        #expect(try StatementMeasurement.check("SELECT * FROM t FOR UPDATE", driver: .postgres))
        // A sequence keeps its value, which the text before the run says.
        #expect(try StatementMeasurement.check("SELECT nextval('s')", driver: .postgres))
    }

    @Test(arguments: [
        ("SELECT 1; SELECT 2", DriverID.postgres, MeasurementRefused.notOneStatement),
        ("DELETE FROM t; COMMIT", .postgres, .notOneStatement),
        ("COMMIT", .postgres, .otherStatement),
        ("BEGIN", .postgres, .otherStatement),
        ("CREATE TABLE t (id int)", .postgres, .otherStatement),
        ("DROP TABLE t", .mysql, .otherStatement),
        ("TRUNCATE TABLE t", .mysql, .otherStatement),
        ("CALL p()", .postgres, .otherStatement),
        ("VACUUM t", .postgres, .otherStatement),
        ("SELECT * INTO b FROM t", .postgres, .otherStatement),
        ("SELECT * INTO b FROM t", .sqlserver, .otherStatement),
        ("SELECT id FROM t INTO OUTFILE 'a'", .mysql, .otherStatement),
        ("EXPLAIN SELECT 1", .postgres, .asksForPlan),
        ("SELECT pg_terminate_backend(1)", .postgres, .actsOutside),
        ("SELECT setval('s', 1)", .postgres, .actsOutside),
        ("SELECT * FROM t", .sqlite, .onlyEstimates),
    ])
    func whatIsRefused(statement: String, driver: DriverID, reason: MeasurementRefused) {
        #expect(throws: reason, "\(statement)") { try StatementMeasurement.check(statement, driver: driver) }
    }

    /// Two statements without a `;`, which SQL Server runs.
    @Test func aSecondStatementOnSQLServerIsRefused() {
        for text in ["DELETE FROM t COMMIT", "SELECT 1 DROP TABLE t", "UPDATE t SET a = 1 EXEC p"] {
            #expect(throws: MeasurementRefused.self, "\(text)") { try StatementMeasurement.check(text, driver: .sqlserver) }
        }
    }

    @Test func whatMySQLMeasures() throws {
        let version = "8.4.13"
        for text in [
            "SELECT 1", "UPDATE a JOIN b ON a.id = b.id SET a.x = 1", "UPDATE a, b SET a.x = 1 WHERE a.id = b.id",
            "DELETE a FROM a JOIN b ON a.id = b.id", "DELETE FROM a USING a JOIN b ON a.id = b.id",
        ] {
            try StatementMeasurement.checkMySQL(text, version: version)
        }
        for text in ["UPDATE a SET x = 1 WHERE id IN (SELECT id FROM b JOIN c USING (id))", "DELETE FROM a WHERE id = 1"] {
            #expect(throws: MeasurementRefused.oneTableOnMySQL, "\(text)") {
                try StatementMeasurement.checkMySQL(text, version: version)
            }
        }
        #expect(throws: MeasurementRefused.insertOnMySQL) {
            try StatementMeasurement.checkMySQL("INSERT INTO a SELECT * FROM b", version: version)
        }
        for old in ["8.0.40", "8.2.0", "5.7.44-log"] {
            #expect(throws: MeasurementRefused.needsNewerServer(version: old)) {
                try StatementMeasurement.checkMySQL("SELECT 1", version: old)
            }
        }
        for new in ["8.3.0", "9.7.4", "26.10.0"] { try StatementMeasurement.checkMySQL("SELECT 1", version: new) }
    }

    @Test func aTableWithoutTransactionsIsRefused() async throws {
        func refusal(_ found: String?) async -> MeasurementRefused? {
            let main = RecordedConnection(matching: .contains, replies: [
                .rows("VERSION()", columns: ["v"], rows: [[.text("11.8.10-MariaDB")]]),
                .rows("information_schema.TABLES", columns: ["t"], rows: found.map { [[.text($0)]] } ?? []),
            ])
            do {
                _ = try await StatementMeasurement.prepare(Self.write, on: session(.mysql, main: main))
                return nil
            } catch {
                return error as? MeasurementRefused
            }
        }
        #expect(await refusal("0t") == .tableWithoutTransactions("t"))
        #expect(await refusal("1late") == .view("late"))
        #expect(await refusal(nil) == nil)
    }

    // MARK: Approval

    /// The text that is sent asks for the same approval as the statement.
    @Test func measuringAWriteNeedsTheApprovalOfRunningIt() async throws {
        let mariaDB = RecordedConnection(matching: .contains, replies: [
            .rows("VERSION()", columns: ["v"], rows: [[.text("11.8.10-MariaDB")]])
        ])
        let mySQL = RecordedConnection(matching: .contains, replies: [
            .rows("VERSION()", columns: ["v"], rows: [[.text("8.4.13")]])
        ])
        let writes = ["DELETE FROM t", Self.write, "UPDATE t SET a = 1", "INSERT INTO t (id) VALUES (1)", "SELECT 1"]
        let several = ["UPDATE a JOIN b ON a.id = b.id SET a.x = 1", "DELETE a FROM a JOIN b ON a.id = b.id"]
        for isProduction in [false, true] {
            for (session, statements) in [
                (session(isProduction: isProduction), writes), (session(.sqlserver, isProduction: isProduction), writes),
                (session(.mysql, isProduction: isProduction, main: mariaDB), writes + several),
                (session(.mysql, isProduction: isProduction, main: mySQL), several),
            ] {
                for statement in statements {
                    let measurement = try await StatementMeasurement.prepare(statement, on: session)
                    func level(_ text: String) -> DangerLevel {
                        ProtectionGate.level(
                            for: [DangerGuard.classify(text, driver: session.config.driver)],
                            policy: QueryService.policy(for: session), target: WriteTarget(session: session)
                        )
                    }
                    #expect(level(measurement.text) == level(statement), "\(measurement.text)")
                    if isProduction, measurement.isWrite { #expect(level(measurement.text) != .safe, "\(statement)") }
                }
            }
        }
    }

    @Test func nothingIsOpenedOrSentWithoutApproval() async throws {
        let own = RecordedConnection(matching: .contains, replies: [Self.plan])
        let session = self.session(isProduction: true, own: own)
        let measurement = try await StatementMeasurement.prepare(Self.write, on: session)
        #expect(await measurement.authorize(on: session, presenter: nil) == nil)
        #expect(await measurement.authorize(on: session, presenter: Answers(isApproved: false)) == nil)
        #expect(!Driver.opened.withLock { $0.contains(session.config.name) })
        #expect(own.statements.isEmpty)
    }

    // MARK: The run

    @Test func aWriteIsRolledBackOnItsOwnConnection() async throws {
        let own = RecordedConnection(matching: .contains, replies: [Self.plan])
        let main = RecordedConnection(matching: .contains)
        let plan = try await measure(Self.write, on: session(own: own, main: main))
        #expect(plan.format == .postgresJSON && plan.rows == [[.json("[]")]])
        #expect(own.statements.count == 3)
        #expect(own.statements.first == "BEGIN" && own.statements.last == "ROLLBACK")
        #expect(own.statements[1].contains("ANALYZE") && own.statements[1].hasSuffix(Self.write))
        #expect(main.statements.isEmpty)
    }

    /// PostgreSQL refuses a write in it, also one of a function.
    @Test func aReadRunsInAReadOnlyTransaction() async throws {
        let own = RecordedConnection(matching: .contains, replies: [Self.plan])
        _ = try await measure("SELECT * FROM t", on: session(own: own))
        #expect(own.statements.first == "BEGIN READ ONLY")
    }

    /// The rows of the statement and the plan of a trigger come as well.
    @Test func onlyThePlanOfTheStatementIsKept() async throws {
        let own = RecordedConnection(matching: .contains, replies: [
            .rows("SELECT", columns: ["id"], rows: [[.int(1)]])
        ])
        await #expect(throws: PlanIncomplete.self) { try await measure("SELECT id FROM t", on: session(.sqlserver, own: own)) }
        #expect(own.statements.prefix(1) == ["SET STATISTICS XML ON"] && own.statements.last?.contains("ROLLBACK") == true)
    }

    @Test func stopEndsTheStatementAndRollsBack() async throws {
        let held = HeldStatement("EXPLAIN")
        let own = RecordedConnection(matching: .contains, replies: [Self.plan], hold: held.hold), session = self.session(own: own)
        let stop = MeasurementStop()
        let running = Task { try await measure(Self.write, on: session, stop: stop) }
        try await until { own.statements.contains { $0.hasSuffix(Self.write) } }
        stop.stop()
        await #expect(throws: MeasurementEnded.stopped) { try await running.value }
        #expect(own.statements.last == "ROLLBACK")
    }

    @Test func theTimeLimitEndsTheStatementAndRollsBack() async throws {
        let held = HeldStatement("EXPLAIN")
        let own = RecordedConnection(matching: .contains, replies: [Self.plan], hold: held.hold), session = self.session(own: own)
        await #expect(throws: MeasurementEnded.timeLimit(.milliseconds(5))) {
            try await measure(Self.write, on: session, limit: .milliseconds(5))
        }
        #expect(own.statements.last == "ROLLBACK")
    }

    @Test func stoppedBeforeItBeginsNothingIsSent() async throws {
        let own = RecordedConnection(matching: .contains, replies: [Self.plan]), session = self.session(own: own)
        let stop = MeasurementStop()
        stop.stop()
        await #expect(throws: MeasurementEnded.stopped) { try await measure(Self.write, on: session, stop: stop) }
        #expect(!own.statements.contains { $0.hasSuffix(Self.write) })
    }

    /// Not tried again, and nothing more is sent.
    @Test func aLostConnectionLeavesTheResultUnknown() async throws {
        let own = RecordedConnection(matching: .contains, replies: [
            .fails("EXPLAIN", with: DriverError.connectionLost("reset by peer"))
        ])
        await #expect(throws: MeasurementEnded.lost) { try await measure(Self.write, on: session(own: own)) }
        #expect(own.statements.count { $0.hasSuffix(Self.write) } == 1 && own.statements.last != "ROLLBACK")
    }

    /// The server takes no notice of being told to stop.
    @Test func aServerThatDoesNotAnswerIsNotWaitedFor() async throws {
        let isOver = FirstAnswer<Void>()
        let own = RecordedConnection(matching: .contains, replies: [Self.plan]) { sql in
            guard sql.contains("EXPLAIN") else { return }
            await isOver.value()
        }
        defer { isOver.give(()) }
        await #expect(throws: MeasurementEnded.lost) {
            try await measure(Self.write, on: session(own: own), limit: .milliseconds(1), patience: .milliseconds(1))
        }
    }

    @Test func aRollbackThatIsNotConfirmedIsSaid() async throws {
        let refused = RecordedConnection.Reply.fails("ROLLBACK", with: DriverError.queryFailed(message: "no", code: nil))
        let own = RecordedConnection(matching: .contains, replies: [Self.plan, refused])
        await #expect(throws: MeasurementEnded.notRolledBack("no")) { try await measure(Self.write, on: session(own: own)) }
        // A read has nothing to take back.
        let other = RecordedConnection(matching: .contains, replies: [Self.plan, refused])
        _ = try await measure("SELECT 1", on: session(own: other))
    }

    @Test func theErrorOfTheServerIsPassedOn() async throws {
        let own = RecordedConnection(matching: .contains, replies: [
            .fails("EXPLAIN", with: DriverError.queryFailed(message: "no such table", code: nil))
        ])
        await #expect(throws: DriverError.self) { try await measure(Self.write, on: session(own: own)) }
        #expect(own.statements.last == "ROLLBACK")
    }

    // MARK: What the session has and the measurement does not

    @Test func whatIsNotSeenIsKnownBefore() async throws {
        let session = self.session()
        #expect(try await StatementMeasurement.prepare("SELECT 1", on: session).unseen.isEmpty)
        for sql in ["CREATE TEMP TABLE a (id int)", "BEGIN"] {
            for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
        }
        #expect(try await StatementMeasurement.prepare("SELECT 1", on: session).unseen == [.openTransaction, .sessionState])
        SessionStateTracker.shared.forget(sessionID: session.id)
    }
}
