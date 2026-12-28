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
        _ statement: String, on session: Session, limit: Duration = .seconds(3_600), stop: MeasurementStop = MeasurementStop()
    ) async throws -> MeasuredStatement {
        let measurement = try await StatementMeasurement.prepare(statement, on: session)
        let authorization = try #require(await measurement.authorize(on: session, presenter: Answers(isApproved: true)))
        return try await measurement.run(
            on: session, limit: limit, authorization: authorization, stop: stop, patience: .seconds(3_600), driverType: { _ in Driver.self }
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
        #expect(try StatementMeasurement.check("SELECT * FROM t WITH (UPDLOCK)", driver: .sqlserver))
        // Read as the engine at hand does.
        for (read, driver) in [
            ("SELECT * FROM v WHERE a LIKE 'a\\_%'", DriverID.mysql), ("SELECT id # comment\nFROM t", .mysql),
            ("SELECT id --only this\nFROM t", .postgres), ("SELECT [update] FROM [t]", .sqlserver),
        ] {
            #expect(try !StatementMeasurement.check(read, driver: driver), "\(read)")
        }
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
        ("SELECT \"dblink_exec\"('x', 'DELETE FROM t')", .postgres, .actsOutside),
        ("SELECT * FROM U&\"dblin\\006b\"('x') AS t(id int)", .postgres, .actsOutside),
        ("INSERT INTO t SELECT * FROM OPENROWSET('SQLNCLI', 'x', 'SELECT 1')", .sqlserver, .actsOutside),
        ("DELETE FROM OPENQUERY(other, 'SELECT * FROM t')", .sqlserver, .actsOutside),
        ("INSERT INTO OPENQUERY(other, 'SELECT a FROM t') VALUES (1)", .sqlserver, .actsOutside),
        ("INSERT TOP (1) INTO OPENQUERY(other, 'SELECT a FROM t') SELECT 1", .sqlserver, .actsOutside),
        ("INSERT INTO [OPENQUERY] (other, 'SELECT a FROM t') VALUES (1)", .sqlserver, .actsOutside),
        ("INSERT INTO OPENROWSET('SQLNCLI', 'x', 'SELECT a FROM t') VALUES (1)", .sqlserver, .actsOutside),
        ("INSERT INTO OPENDATASOURCE('SQLNCLI', 'x').shop.dbo.t VALUES (1)", .sqlserver, .actsOutside),
        ("INSERT OPENQUERY(other, 'SELECT a FROM t') VALUES (1)", .sqlserver, .actsOutside),
        ("UPDATE OPENQUERY(other, 'SELECT a FROM t') SET a = 1", .sqlserver, .actsOutside),
        (
            "MERGE INTO OPENQUERY(other, 'SELECT a FROM t') AS o USING s ON o.a = s.a WHEN MATCHED THEN DELETE;",
            .sqlserver, .actsOutside
        ),
        (
            "MERGE OPENROWSET('SQLNCLI', 'x', 'SELECT a FROM t') AS o USING s ON o.a = s.a WHEN MATCHED THEN DELETE;",
            .sqlserver, .actsOutside
        ),
        ("SELECT sys_exec('ls')", .mysql, .actsOutside),
        ("INSERT INTO t EXEC p", .sqlserver, .runsProcedure),
        ("INSERT INTO t (a) EXECUTE master..xp_cmdshell 'dir'", .sqlserver, .runsProcedure),
        ("INSERT INTO t EXEC ('SELECT 1') AT other", .sqlserver, .runsProcedure),
        ("UPDATE t SET a = 1 EXEC p", .sqlserver, .runsProcedure),
        ("UPDATE other.shop.dbo.t SET a = 1", .sqlserver, .otherServer),
        ("DELETE FROM [other].[shop]..[t]", .sqlserver, .otherServer),
        ("COPY t TO PROGRAM 'cat'", .postgres, .otherStatement),
        ("LOAD DATA INFILE 'a' INTO TABLE t", .mysql, .otherStatement),
        ("DELETE FROM t WHERE a = 'x\\' OR b = ' OR 1 = 1", .mysql, .unclear),
        ("DELETE FROM t WHERE a = 'open", .postgres, .unclear),
        ("SELECT * FROM t", .sqlite, .onlyEstimates),
    ])
    func whatIsRefused(statement: String, driver: DriverID, reason: MeasurementRefused) {
        #expect(throws: reason, "\(statement)") { try StatementMeasurement.check(statement, driver: driver) }
    }

    /// Text that one engine reads otherwise than another, and names in quotes.
    @Test(arguments: [
        ("SELECT id --only this\nFROM t", DriverID.postgres), ("SELECT * FROM t WHERE a LIKE 'a\\_%'", .postgres),
        ("SELECT * FROM t WHERE a LIKE 'a\\_%'", .mysql), ("SELECT data #>> '{a}' FROM t", .postgres),
        ("SELECT $$text$$", .postgres), ("SELECT id # comment\nFROM t", .mysql), ("SELECT \"myFunc\"(id) FROM t", .postgres),
        ("SELECT * FROM generate_series(1, 2) AS \"g\"(n)", .postgres), ("SELECT [exec] FROM t", .sqlserver),
        ("SELECT 'EXEC p' AS text /* EXEC */ FROM t", .sqlserver),
        ("SELECT * FROM shop.dbo.t WHERE a = 1.5", .sqlserver),
        ("SELECT * FROM t WHERE a = :a AND b > :b", .sqlserver), ("DELETE FROM t WHERE a = :a", .sqlserver),
        ("UPDATE t SET a = b.a FROM shop.dbo.t b", .sqlserver),
        ("INSERT INTO app.http (a) VALUES (1)", .postgres),
    ])
    func whatIsHarmlessIsMeasured(statement: String, driver: DriverID) throws {
        _ = try StatementMeasurement.check(statement, driver: driver)
    }

    @Test func whetherMeasuringIsOffered() {
        func isOffered(_ statement: String, _ driver: DriverID, _ version: String?) -> Bool {
            StatementMeasurement.mayMeasure(statement, driver: driver, version: version)
        }
        #expect(isOffered(Self.write, .postgres, nil) && !isOffered("SELECT 1", .sqlite, "3.50"))
        #expect(isOffered("SELECT 1", .mysql, "8.4.13") && !isOffered("SELECT 1", .mysql, "8.0.40"))
        #expect(!isOffered("SELECT 1", .mysql, nil) && !isOffered(Self.write, .mysql, "8.4.13"))
        #expect(isOffered(Self.write, .mysql, "11.8.10-MariaDB") && isOffered(Self.write, .mysql, "11.8.10-mariadb"))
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

    /// Nor one that something outside the database keeps.
    @Test func aForeignTableIsRefused() async throws {
        for (driver, view) in [(DriverID.postgres, "pg_foreign_table"), (.sqlserver, "sys.external_tables")] {
            let main = RecordedConnection(matching: .contains, replies: [
                .rows("OBJECT_ID", columns: ["n"], rows: [[.int(1)]]), .rows(view, columns: ["t"], rows: [[.text("2t")]]),
            ])
            let session = self.session(driver, main: main)
            await #expect(throws: MeasurementRefused.foreignTable("t")) {
                try await StatementMeasurement.prepare(Self.write, on: session)
            }
            _ = try await StatementMeasurement.prepare("SELECT * FROM t", on: session)
        }
        // SQL Server before 2016 does not know the view. An error for it could
        // end the transaction of the session.
        let old = RecordedConnection(matching: .contains, replies: [.rows("OBJECT_ID", columns: ["n"], rows: [[.int(0)]])])
        _ = try await StatementMeasurement.prepare(Self.write, on: session(.sqlserver, main: old))
        #expect(!old.statements.contains { $0.contains("FROM sys.external_tables") })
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

    /// A rollback leaves things behind, such as the numbers a sequence gave,
    /// and the server need not be in the mode itself.
    @Test func aWriteIsNotMeasuredInReadOnlyMode() async throws {
        let session = session()
        session.tightenProtection(by: ConnectionProtection(isReadOnly: true))
        let write = try await StatementMeasurement.prepare(Self.write, on: session)
        #expect(await write.authorize(on: session, presenter: Answers(isApproved: true)) == nil)
        let read = try await StatementMeasurement.prepare("SELECT 1", on: session)
        let approval = await read.authorize(on: session, presenter: nil)
        #expect(approval != nil)
        approval?.finish()
    }

    /// The mode, or a stricter level, that comes after the approval.
    @Test(arguments: [ConnectionProtection(isReadOnly: true), ConnectionProtection(confirmation: .everyWrite)])
    func aStricterSettingStopsAnApprovedMeasurement(protection: ConnectionProtection) async throws {
        let own = RecordedConnection(matching: .contains, replies: [Self.plan])
        let session = session(own: own)
        let measurement = try await StatementMeasurement.prepare(Self.write, on: session)
        let approval = try #require(await measurement.authorize(on: session, presenter: Answers(isApproved: true)))
        session.tightenProtection(by: protection)
        await #expect(throws: DriverError.self) {
            _ = try await measurement.run(on: session, authorization: approval, patience: .seconds(3_600), driverType: { _ in Driver.self })
        }
        #expect(!own.statements.contains { $0.contains(Self.write) })
    }

    @Test func aWriteIsRolledBackOnItsOwnConnection() async throws {
        let own = RecordedConnection(matching: .contains, replies: [Self.plan])
        let main = RecordedConnection(matching: .contains)
        let measured = try await measure(Self.write, on: session(own: own, main: main))
        #expect(measured.plan.format == .postgresJSON && measured.plan.rows == [[.json("[]")]] && measured.unconfirmed == nil)
        #expect(own.statements.count == 3)
        #expect(own.statements.first == "BEGIN" && own.statements.last == "ROLLBACK")
        #expect(own.statements[1].contains("ANALYZE") && own.statements[1].hasSuffix(Self.write))
        // Whether the table belongs to another server.
        #expect(main.statements.count == 1 && main.statements[0].contains("pg_foreign_table"))
    }

    /// The approved text is the one as written, and the values go apart from it.
    @Test func theValuesOfParametersAreBound() async throws {
        let statement = "SELECT * FROM t WHERE id = :id"
        let value = TypedParameter(name: ":id", type: .integer, value: .int(7))
        let own = RecordedConnection(matching: .contains, replies: [Self.plan]), session = self.session(own: own)
        let measurement = try await StatementMeasurement.prepare(statement, binding: [value], on: session)
        #expect(measurement.text.hasSuffix(statement))
        let authorization = try #require(await measurement.authorize(on: session, presenter: Answers(isApproved: true)))
        let measured = try await measurement.run(
            on: session, limit: .seconds(3_600), authorization: authorization, stop: MeasurementStop(),
            patience: .seconds(3_600), driverType: { _ in Driver.self }
        )
        #expect(measured.plan.rows == [[.json("[]")]])
        let sent = try #require(own.calls.first { $0.parameterCount > 0 })
        #expect(sent.sql?.hasSuffix("WHERE id = $1::integer") == true && sent.parameterCount == 1)
        #expect(own.calls.filter { $0.parameterCount > 0 }.count == 1)
        #expect(!own.statements.contains { $0.contains(":id") })
    }

    @Test func aStatementWithoutAllItsValuesIsNotMeasured() async throws {
        let value = TypedParameter(name: ":id", type: .integer, value: .int(7))
        let main = RecordedConnection(matching: .contains), session = self.session(main: main)
        await #expect(throws: ParameterMissing(name: ":name")) {
            try await StatementMeasurement.prepare("DELETE FROM t WHERE id = :id AND name = :name", binding: [value], on: session)
        }
        #expect(main.statements.isEmpty)
        let maria = RecordedConnection(matching: .contains, replies: [
            .rows("VERSION()", columns: ["v"], rows: [[.text("11.8.10-MariaDB")]])
        ])
        await #expect(throws: MeasurementRefused.parametersOnMariaDB) {
            try await StatementMeasurement.prepare(
                "SELECT * FROM t WHERE id = :id", binding: [value], on: self.session(.mysql, main: maria)
            )
        }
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
        // The time can be over before the statement is sent. Then the run does
        // not wait for the end of the transaction.
        try await until { own.isClosed }
        #expect(own.statements.last == "ROLLBACK")
    }

    @Test func stoppedBeforeItBeginsNothingIsSent() async throws {
        let own = RecordedConnection(matching: .contains, replies: [Self.plan]), session = self.session(own: own)
        let stop = MeasurementStop()
        stop.stop()
        await #expect(throws: MeasurementEnded.neverSent) { try await measure(Self.write, on: session, stop: stop) }
        try await until { own.isClosed }
        #expect(own.statements.isEmpty && !stop.wasSent)
    }

    /// Stop does not wait for a server that does not answer before it has the
    /// statement.
    @Test func stopEndsTheSetup() async throws {
        let isOver = FirstAnswer<Void>()
        let own = RecordedConnection(matching: .contains, replies: [Self.plan]) { sql in
            if sql == "BEGIN" { await isOver.value() }
        }
        let stop = MeasurementStop(), session = self.session(own: own)
        let isUndoing = Mutex(false)
        let measurement = try await StatementMeasurement.prepare(Self.write, on: session)
        let authorization = try #require(await measurement.authorize(on: session, presenter: Answers(isApproved: true)))
        let running = Task {
            try await measurement.run(
                on: session, limit: .seconds(3_600), authorization: authorization, stop: stop,
                undoing: { isUndoing.withLock { $0 = true } }, patience: .seconds(3_600), driverType: { _ in Driver.self }
            )
        }
        try await until { own.statements == ["BEGIN"] }
        #expect(!stop.stop())
        await #expect(throws: MeasurementEnded.neverSent) { _ = try await running.value }
        isOver.give(())
        try await until { own.isClosed }
        #expect(!own.statements.contains { $0.hasSuffix(Self.write) })
        #expect(!isUndoing.withLock { $0 })
    }

    /// Not tried again, and nothing more is sent.
    @Test func aLostConnectionLeavesTheResultUnknown() async throws {
        let own = RecordedConnection(matching: .contains, replies: [
            .fails("EXPLAIN", with: DriverError.connectionLost("reset by peer"))
        ])
        await #expect(throws: MeasurementEnded.lost) { try await measure(Self.write, on: session(own: own)) }
        #expect(own.statements.count { $0.hasSuffix(Self.write) } == 1 && own.statements.last != "ROLLBACK")
    }

    /// The server takes no notice of being told to stop. The user leaves, and
    /// the statement is rolled back once the server answers.
    @Test func aServerThatDoesNotAnswerCanBeLeft() async throws {
        let isOver = FirstAnswer<Void>()
        let own = RecordedConnection(matching: .contains, replies: [Self.plan]) { sql in
            if sql.contains("EXPLAIN") { await isOver.value() }
        }
        let stop = MeasurementStop(), session = self.session(own: own)
        let running = Task { try await measure(Self.write, on: session, stop: stop) }
        try await until { own.statements.contains { $0.hasSuffix(Self.write) } }
        stop.stop()
        stop.leave()
        await #expect(throws: MeasurementEnded.notUndone(.notWaitedFor, cause: nil)) { try await running.value }
        #expect(own.statements.last != "ROLLBACK")
        isOver.give(())
        try await until { own.isClosed }
        #expect(own.statements.last == "ROLLBACK")
    }

    /// A long rollback is neither cut off nor in the way of the plan.
    @Test func thePlanIsKeptWhenTheUserLeavesALongRollback() async throws {
        let isUndone = FirstAnswer<Void>()
        let own = RecordedConnection(matching: .contains, replies: [Self.plan]) { sql in
            if sql == "ROLLBACK" { await isUndone.value() }
        }
        let stop = MeasurementStop(), session = self.session(own: own)
        let running = Task { try await measure(Self.write, on: session, stop: stop) }
        try await until { own.statements.last == "ROLLBACK" }
        #expect(!own.isClosed)
        // As the time limit does.
        stop.stop()
        stop.leave()
        let measured = try await running.value
        #expect(measured.plan.rows == [[.json("[]")]] && measured.unconfirmed == .notWaitedFor)
        #expect(!own.isClosed && own.cancelRequests == 0)
        isUndone.give(())
        try await until { own.isClosed }
    }

    @Test func aRollbackThatIsNotConfirmedIsSaid() async throws {
        let refused = RecordedConnection.Reply.fails("ROLLBACK", with: DriverError.queryFailed(message: "no", code: nil))
        let lost = RecordedConnection.Reply.fails("ROLLBACK", with: DriverError.connectionLost("reset by peer"))
        for (reply, unconfirmed) in [(refused, Unconfirmed.refused("no")), (lost, .connectionLost)] {
            let own = RecordedConnection(matching: .contains, replies: [Self.plan, reply])
            #expect(try await measure(Self.write, on: session(own: own)).unconfirmed == unconfirmed)
            // The error of the statement is not lost either.
            let failing = RecordedConnection(matching: .contains, replies: [
                .fails("EXPLAIN", with: DriverError.queryFailed(message: "duplicate key", code: nil)), reply,
            ])
            await #expect(throws: MeasurementEnded.notUndone(unconfirmed, cause: "duplicate key")) {
                try await measure(Self.write, on: session(own: failing))
            }
            // A read has nothing to take back.
            let other = RecordedConnection(matching: .contains, replies: [Self.plan, reply])
            #expect(try await measure("SELECT 1", on: session(own: other)).unconfirmed == nil)
        }
    }

    /// SQL Server has no transaction left after some errors, and refuses
    /// ROLLBACK then.
    @Test func aTransactionThatTheServerEndedIsNotRolledBackAgain() async throws {
        let failure = DriverError.queryFailed(message: "Conversion failed", code: 245)
        func own(state: Int64, isMarkLeft: Int64?) -> RecordedConnection {
            RecordedConnection(matching: .contains, replies: [
                .fails("DELETE", with: failure), .completes("SAVE"), .rows("XACT_STATE", columns: ["s"], rows: [[.int(state)]]),
                .rows("OBJECT_ID", columns: ["m"], rows: isMarkLeft.map { [[.int($0)]] } ?? []),
                .fails("ROLLBACK", with: DriverError.queryFailed(message: "no corresponding BEGIN", code: 3903)),
            ])
        }
        let undone = own(state: 0, isMarkLeft: 0)
        await #expect(throws: MeasurementEnded.notUndone(.endedEarly, cause: "Conversion failed")) {
            try await measure(Self.write, on: session(.sqlserver, own: undone))
        }
        #expect(!undone.statements.contains { $0.contains("ROLLBACK") })
        #expect(undone.statements.prefix(4).suffix(2) == [
            "CREATE TABLE #berrydb_measured (id int)", "SAVE TRANSACTION berrydb_measured",
        ])
        await #expect(throws: MeasurementEnded.notUndone(.committed, cause: "Conversion failed")) {
            try await measure(Self.write, on: session(.sqlserver, own: own(state: 0, isMarkLeft: 1)))
        }
        await #expect(throws: MeasurementEnded.notUndone(.refused(""), cause: "Conversion failed")) {
            try await measure(Self.write, on: session(.sqlserver, own: own(state: 0, isMarkLeft: nil)))
        }
        await #expect(throws: MeasurementEnded.notUndone(.refused("no corresponding BEGIN"), cause: "Conversion failed")) {
            try await measure(Self.write, on: session(.sqlserver, own: own(state: -1, isMarkLeft: 0)))
        }
    }

    /// The transaction that is open afterwards can be another one than the one
    /// that was begun, without an error.
    @Test func aTransactionThatATriggerBeganIsNotTakenForTheFirst() async throws {
        let plan = RecordedConnection.Reply.rows("DELETE", columns: ["Microsoft SQL Server 2005 XML Showplan"], rows: [[.text("<x/>")]])
        func run(savepoint: Bool, mark: Int64) async throws -> (Unconfirmed?, [String]) {
            let gone = DriverError.queryFailed(message: "Cannot roll back berrydb_measured.", code: 6401)
            let own = RecordedConnection(matching: .contains, replies: [
                plan, .rows("XACT_STATE", columns: ["s"], rows: [[.int(1)]]), .rows("OBJECT_ID", columns: ["m"], rows: [[.int(mark)]]),
            ] + (savepoint ? [] : [.fails("ROLLBACK TRANSACTION berrydb_measured", with: gone)]))
            let measured = try await measure(Self.write, on: session(.sqlserver, own: own))
            return (measured.unconfirmed, own.statements.filter { $0.contains("ROLLBACK") })
        }
        let both = ["ROLLBACK TRANSACTION berrydb_measured", "ROLLBACK TRANSACTION"]
        for (savepoint, mark, unconfirmed) in [
            (true, Int64(0), nil), (false, 0, Unconfirmed.endedEarly), (false, 1, .committed), (true, 1, .committed),
        ] {
            let (found, rollbacks) = try await run(savepoint: savepoint, mark: mark)
            #expect(found == unconfirmed && rollbacks == both, "\(savepoint) \(mark)")
        }
    }

    /// With XACT_ABORT on, the refused rollback to the savepoint ends the
    /// transaction that a trigger began, and ROLLBACK finds none.
    @Test func whatXactAbortEndsIsNotRolledBackAgain() async throws {
        let plan = RecordedConnection.Reply.rows("DELETE", columns: ["Microsoft SQL Server 2005 XML Showplan"], rows: [[.text("<x/>")]])
        let gone = DriverError.queryFailed(message: "Cannot roll back berrydb_measured.", code: 6401)
        let none = DriverError.queryFailed(message: "no corresponding BEGIN", code: 3903)
        func state(_ value: Int64) -> RecordedConnection.Reply { .rows("XACT_STATE", columns: ["s"], rows: [[.int(value)]]) }
        for (mark, unconfirmed) in [(Int64(0), Unconfirmed.endedEarly), (1, .committed)] {
            let own = RecordedConnection(matching: .contains, replies: [
                plan, state(1).once, state(0), .rows("OBJECT_ID", columns: ["m"], rows: [[.int(mark)]]),
                .fails("ROLLBACK TRANSACTION berrydb_measured", with: gone), .fails("ROLLBACK", with: none),
            ])
            let measured = try await measure(Self.write, on: session(.sqlserver, own: own))
            #expect(measured.unconfirmed == unconfirmed)
            #expect(own.statements.filter { $0.contains("ROLLBACK") } == ["ROLLBACK TRANSACTION berrydb_measured"])
        }
    }

    /// The transaction was over although the server did not say so before.
    @Test func aRefusedRollbackWithoutATransactionTellsWhatBecameOfTheChanges() async throws {
        let plan = RecordedConnection.Reply.rows("DELETE", columns: ["Microsoft SQL Server 2005 XML Showplan"], rows: [[.text("<x/>")]])
        let none = DriverError.queryFailed(message: "no corresponding BEGIN", code: 3903)
        let unread = RecordedConnection.Reply.rows("XACT_STATE", columns: ["s"], rows: [])
        for (mark, unconfirmed) in [(Int64(0), Unconfirmed.endedEarly), (1, .committed)] {
            let own = RecordedConnection(matching: .contains, replies: [
                plan, unread.once, unread.once, .rows("XACT_STATE", columns: ["s"], rows: [[.int(0)]]),
                .rows("OBJECT_ID", columns: ["m"], rows: [[.int(mark)]]), .fails("ROLLBACK", with: none),
            ])
            #expect(try await measure(Self.write, on: session(.sqlserver, own: own)).unconfirmed == unconfirmed)
        }
    }

    /// The rollback succeeds and says so in a warning only.
    @Test func whatMySQLKeepsAfterARollbackIsSaid() async throws {
        func unconfirmed(_ warnings: [[BerryValue]]) async throws -> Unconfirmed? {
            let main = RecordedConnection(matching: .contains, replies: [
                .rows("VERSION()", columns: ["v"], rows: [[.text("11.8.10-MariaDB")]])
            ])
            let own = RecordedConnection(matching: .contains, replies: [
                .rows("ANALYZE", columns: ["ANALYZE"], rows: [[.text("{}")]]),
                .rows("SHOW WARNINGS", columns: ["Level", "Code", "Message"], rows: warnings),
            ])
            let found = try await measure(Self.write, on: session(.mysql, own: own, main: main)).unconfirmed
            #expect(own.statements.suffix(2) == ["ROLLBACK", "SHOW WARNINGS"])
            return found
        }
        #expect(try await unconfirmed([]) == nil)
        #expect(try await unconfirmed([[.text("Note"), .int(1051), .text("Unknown table")]]) == nil)
        #expect(try await unconfirmed([[.text("Warning"), .int(1196), .text("Some")]]) == .partly("Some"))
    }

    /// A deadlock rolls back within the statement. MariaDB warns there of what
    /// stays, and has nothing left to warn of after the ROLLBACK.
    @Test func whatADeadlockKeepsIsSaid() async throws {
        func ending(_ warnings: RecordedConnection.Reply, rollback: [RecordedConnection.Reply] = []) async throws -> (any Error)? {
            let main = RecordedConnection(matching: .contains, replies: [
                .rows("VERSION()", columns: ["v"], rows: [[.text("11.8.10-MariaDB")]])
            ])
            let own = RecordedConnection(matching: .contains, replies: [
                .fails("ANALYZE", with: DriverError.queryFailed(message: "Deadlock found", code: 1213)), warnings,
            ] + rollback)
            let error = await #expect(throws: (any Error).self) { try await measure(Self.write, on: session(.mysql, own: own, main: main)) }
            let last = own.statements.drop { !$0.contains("ANALYZE") }.dropFirst()
            #expect(last.starts(with: ["SHOW WARNINGS", "ROLLBACK"]), "\(last)")
            return error
        }
        let columns = ["Level", "Code", "Message"]
        let warning = RecordedConnection.Reply.rows(
            "SHOW WARNINGS", columns: columns, rows: [[.text("Warning"), .int(1196), .text("Some")]]
        ).once
        let kept = try await ending(warning)
        #expect(kept as? MeasurementEnded == .notUndone(.partly("Some"), cause: "Deadlock found"))
        // What stays is known, whatever becomes of the ROLLBACK.
        let lost = RecordedConnection.Reply.fails("ROLLBACK", with: DriverError.connectionLost("reset by peer"))
        let keptAndLost = try await ending(warning, rollback: [lost])
        #expect(keptAndLost as? MeasurementEnded == .notUndone(.partly("Some"), cause: "Deadlock found"))
        let unread = try await ending(.fails("SHOW WARNINGS", with: DriverError.queryFailed(message: "no", code: nil)))
        guard case .notUndone(.refused, _)? = unread as? MeasurementEnded else {
            Issue.record("\(String(describing: unread))")
            return
        }
        #expect(try await ending(.rows("SHOW WARNINGS", columns: columns, rows: [])) is DriverError)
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
