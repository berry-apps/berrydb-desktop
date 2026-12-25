import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Read-only mode")
struct ReadOnlyModeTests {
    private static let policy = ProtectionPolicy(
        ConnectionProtection(confirmation: .never, isReadOnly: true), softDeletionConfirms: false
    )

    private static func target(_ driver: DriverID? = .postgres) -> WriteTarget {
        WriteTarget(sessionID: UUID(), connectionName: "Orders", databaseName: "appdb", driver: driver)
    }

    /// Keeps the refusals it was given and approves whatever it is asked.
    private final class Presenter: WritePrompter, @unchecked Sendable {
        private let lock = NSLock()
        private var refused: [ReadOnlyRefusal] = []
        private var asked = 0
        var refusals: [ReadOnlyRefusal] { lock.withLock { refused } }
        var prompts: Int { lock.withLock { asked } }

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            lock.withLock { asked += 1 }
            return .approved(typed: prompt.expectedTypedName)
        }

        func explain(_ refusal: ReadOnlyRefusal, on target: WriteTarget) async {
            lock.withLock { refused.append(refusal) }
        }
    }

    // MARK: Statements

    @Test(arguments: [
        (.postgres, "SELECT * FROM t"),
        (.postgres, "WITH a AS (SELECT 1) SELECT * FROM a"),
        (.postgres, "EXPLAIN SELECT * FROM t"),
        (.postgres, "EXPLAIN DELETE FROM t"),
        (.mysql, "EXPLAIN DELETE FROM t"),
        (.postgres, "BEGIN"),
        (.postgres, "COMMIT"),
        (.postgres, "ROLLBACK TO a"),
        (.postgres, "SET search_path = shop"),
        (.postgres, "SHOW server_version"),
        (.postgres, "SELECT 'read write', 'transaction_read_only'"),
        (.mysql, "SHOW TABLES"),
        (.mysql, "USE shop"),
        (.mysql, "SELECT @@transaction_read_only"),
        (.sqlite, "PRAGMA table_info(t)"),
        (.sqlserver, "SELECT TOP 1 * FROM t"),
        (.libsql, "SELECT 1"),
    ] as [(DriverID, String)])
    func readsAndTransactionsRun(driver: DriverID, sql: String) {
        #expect(ReadOnlyMode.refusal(of: sql, driver: driver) == nil)
    }

    @Test(arguments: [
        "INSERT INTO t VALUES (1)", "UPDATE t SET a = 1 WHERE id = 1", "DELETE FROM t WHERE id = 1", "CREATE TABLE u (id int)",
        "DROP TABLE t", "GRANT SELECT ON t TO ann", "SELECT 1; DELETE FROM t",
        "BEGIN; INSERT INTO t VALUES (1); COMMIT",
    ])
    func writesAreRefusedOnEveryEngine(sql: String) {
        for driver in [DriverID.postgres, .mysql, .sqlite, .sqlserver, .libsql, .dynamodb] {
            #expect(ReadOnlyMode.refusal(of: sql, driver: driver) != nil, "\(driver)")
        }
    }

    @Test(arguments: [
        (.postgres, "WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d", .change),
        (.postgres, "SELECT * FROM t FOR UPDATE", .change),
        (.postgres, "EXPLAIN ANALYZE DELETE FROM t", .change),
        (.mysql, "EXPLAIN ANALYZE DELETE FROM t", .change),
        (.postgres, "SELECT pg_terminate_backend(1)", .change),
        (.postgres, "COMMIT PREPARED 'a'", .change),
        (.postgres, "PREPARE TRANSACTION 'a'", .change),
        (.mysql, "XA COMMIT 'a'", .change),
        (.mysql, "SELECT * FROM t INTO OUTFILE '/tmp/t'", .change),
        (.mysql, "KILL 5", .change),
        (.sqlserver, "SELECT * INTO u FROM t", .change),
        (.mysql, "BEGIN NOT ATOMIC INSERT INTO t VALUES (1); END", .change),
        (.mysql, "SELECT 1 /*! INTO OUTFILE '/tmp/t' */", .change),
        (.mysql, "CALL change_it()", .change),
        (.sqlserver, "EXEC change_it", .change),
        (.postgres, "FROBNICATE t", .unrecognized),
    ] as [(DriverID, String, ReadOnlyRefusal)])
    func whatChangesSomethingInAnotherWayIsRefused(driver: DriverID, sql: String, refusal: ReadOnlyRefusal) {
        #expect(ReadOnlyMode.refusal(of: sql, driver: driver) == refusal)
    }

    @Test(arguments: [
        (.postgres, "SET transaction_read_only = off"),
        (.postgres, "SET default_transaction_read_only TO off"),
        (.postgres, "SET \"default_transaction_read_only\" TO off"),
        (.postgres, "SET SESSION CHARACTERISTICS AS TRANSACTION READ WRITE"),
        (.postgres, "BEGIN READ /* */ WRITE"),
        (.postgres, "RESET ALL"),
        (.postgres, "RESET default_transaction_read_only"),
        (.postgres, "DISCARD ALL"),
        (.postgres, "SELECT set_config('transaction_read_only', 'off', false)"),
        (.mysql, "SET SESSION transaction_read_only = 0"),
        (.mysql, "SET @@session.transaction_read_only = 0"),
        (.mysql, "SET tx_read_only = 0"),
        (.mysql, "START TRANSACTION READ WRITE"),
        (.mysql, "SET SESSION TRANSACTION READ WRITE"),
        (.mysql, "SET STATEMENT max_statement_time = 1 FOR SELECT 1"),
        (.sqlite, "PRAGMA query_only = OFF"),
        (.sqlite, "pragma main.query_only(0)"),
        (.postgres, "SELECT 1; BEGIN READ WRITE"),
    ] as [(DriverID, String)])
    func whatWouldEndTheModeIsRefusedForThatReason(driver: DriverID, sql: String) {
        #expect(ReadOnlyMode.refusal(of: sql, driver: driver) == .endsMode)
    }

    // MARK: Requests

    /// Every kind of request, with a presenter that would approve anything.
    @Test func noApprovalMakesAWriteRun() async {
        let file = URL(filePath: "/dev/null")
        let tool = ExternalToolRun(plan: ExternalToolPlan(executable: .psql, executableURL: file, fileURL: file), estimate: nil)
        let store = Self.target(nil)
        let drop = ClassifiedOperation(effect: .schemaDrop(.drop), display: "drop", typedName: "c")
        let requests: [(WriteRequest, ReadOnlyRefusal)] = [
            (.sqlStatements(["SELECT 1", "INSERT INTO t VALUES (1)"], target: Self.target()), .change),
            (.accountCreation(["CREATE ROLE ann"], highPrivileges: [], target: Self.target()), .change),
            (.sqlStream(name: "dump.sql", byteCount: 1, estimate: nil, target: Self.target()), .file),
            (.sqlStream(name: "backup.json", byteCount: nil, target: store), .file),
            (.externalTool(tool, target: Self.target()), .file),
            (.classified([drop], target: store), .change),
            (.classified([ClassifiedOperation(effect: .unknown, display: "")], target: store), .unrecognized),
        ]
        for (request, refusal) in requests {
            let presenter = Presenter()
            #expect(await ProtectionGate.authorize(request, policy: Self.policy, presenter: presenter) == nil)
            #expect(await ProtectionGate.authorize(request, policy: Self.policy, presenter: nil) == nil)
            #expect(presenter.refusals == [refusal])
            #expect(presenter.prompts == 0)
        }
    }

    @Test(arguments: [SessionAction.endSession, .cancelStatement])
    func noSessionOfTheServerIsEnded(action: SessionAction) async {
        let session = SessionSnapshot(
            key: .init(id: ServerSessionID(41), start: nil), user: "ann", database: "shop", state: .active, rawState: "active", query: ""
        )
        let presenter = Presenter()
        let approval = await ProtectionGate.authorize(
            action, on: session, sql: "SELECT 1", policy: Self.policy, target: Self.target(), presenter: presenter
        )
        #expect(approval == nil)
        #expect(presenter.refusals == [.change])
    }

    @Test func aReadNeedsNobody() async {
        let request = WriteRequest.sqlStatements(["SELECT 1"], target: Self.target())
        #expect(await ProtectionGate.authorize(request, policy: Self.policy, presenter: nil) != nil)
    }

    /// The mode is turned on for an open connection.
    @Test func anApprovalFromBeforeTheModeNoLongerCounts() async throws {
        let writable = ProtectionPolicy(ConnectionProtection(confirmation: .never), softDeletionConfirms: false)
        let target = Self.target(nil)
        let insert = ClassifiedOperation(effect: .dataWrite(.insert, hasTopLevelWhere: true), display: "insert")
        let approval = try #require(await ProtectionGate.authorize(
            .classified([insert], target: target), policy: writable, presenter: nil
        ))
        #expect(approval.covers(insert, sessionID: target.sessionID, policy: writable))
        #expect(!approval.covers(insert, sessionID: target.sessionID, policy: Self.policy))
    }

    // MARK: Sending

    private func session(_ connection: RecordedConnection, protection: ConnectionProtection) -> Session {
        Session(
            id: UUID(), profileID: nil, protection: protection, config: ConnectionConfig(driver: .sqlserver, name: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: SQLiteDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    private func refusal(_ stream: AsyncThrowingStream<ResultEvent, Error>) async -> ReadOnlyRefusal? {
        do {
            for try await _ in stream {}
        } catch DriverError.refusedReadOnly(let refusal) {
            return refusal
        } catch {
            Issue.record("\(error)")
        }
        return nil
    }

    @Test func aRefusedStatementNeverReachesTheServer() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(connection, protection: ConnectionProtection(isReadOnly: true))
        #expect(await refusal(QueryService.execute("SELECT 1", on: session, autoLimit: nil)) == nil)
        for sql in ["DELETE FROM t WHERE id = 1", "FROBNICATE", "SELECT 1; DROP TABLE t"] {
            #expect(await refusal(QueryService.execute(sql, on: session, autoLimit: nil)) != nil)
        }
        #expect(connection.log.calls.compactMap(\.sql) == ["SELECT 1"])
    }

    /// The statement was approved, and waited for its turn, before the mode
    /// was turned on.
    @Test func theModeCountsForAStatementApprovedBeforeIt() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(connection, protection: ConnectionProtection(confirmation: .never))
        let sql = "DELETE FROM t WHERE id = 1"
        let approval = await QueryService.authorize([sql], on: session, presenter: nil)
        #expect(approval != nil)
        session.tightenProtection(by: ConnectionProtection(isReadOnly: true))
        #expect(await refusal(QueryService.execute(sql, on: session, authorization: approval)) == .change)
        #expect(connection.log.calls.isEmpty)
    }

    // MARK: Opening

    /// Whichever of the two places asks for the mode, both have it, and so
    /// does a connection opened again.
    @Test(arguments: [(true, false), (false, true)])
    func theServerAndTheCheckAreInTheModeTogether(inConfig: Bool, inProtection: Bool) async throws {
        let path = NSTemporaryDirectory() + "berrydb-mode-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        var config = ConnectionConfig(driver: .sqlite, name: "shop", filePath: path)
        config.isReadOnly = inConfig
        let manager = ConnectionManager(driverType: { _ in SQLiteDriver.self })
        for _ in 1...2 {
            let session = try await manager.open(config, protection: ConnectionProtection(isReadOnly: inProtection))
            #expect(session.protection.isReadOnly)
            #expect(session.config.isReadOnly)
            // Past the check, the engine itself refuses.
            await #expect(throws: DriverError.self) {
                for try await _ in session.connection.execute("CREATE TABLE t (id int)") {}
            }
            await manager.close(session.id)
        }
    }
}
