import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import BerryTunnel
import Foundation
import Testing

@testable import BerryCore

/// The connections a scripted server gives out, in order.
private final class ReopeningServer: @unchecked Sendable {
    /// By the name of the configuration, because a driver is built with no
    /// arguments.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: ReopeningServer] = [:]
    static func named(_ name: String) -> ReopeningServer? { lock.withLock { servers[name] } }

    let name = UUID().uuidString
    private let lock = NSLock()
    private var waiting: [RecordedConnection]
    private var dialed: [ConnectionConfig] = []

    init(_ connections: [RecordedConnection]) {
        waiting = connections
        Self.lock.withLock { Self.servers[name] = self }
    }

    var configs: [ConnectionConfig] { lock.withLock { dialed } }

    func connect(_ config: ConnectionConfig) throws -> any DriverConnection {
        try lock.withLock {
            dialed.append(config)
            guard !waiting.isEmpty else { throw DriverError.connectionFailed("The server takes no more connections") }
            return waiting.removeFirst()
        }
    }
}

private struct ReopeningDriver: DatabaseDriver {
    static let id = DriverID.mysql
    static let displayName = "Scripted"
    static let capabilities = Capabilities(transactions: true)
    static let dialect: any SQLDialect = MySQLDialect()
    init() {}

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let server = ReopeningServer.named(config.name) else {
            throw DriverError.connectionFailed("No server has this configuration's name")
        }
        return try server.connect(config)
    }
}

/// A session through a real SSH tunnel to a scripted database server, whose
/// SSH server a test can take away and bring back.
private final class DroppableSession: Sendable {
    let session: Session
    let manager: ConnectionManager
    let server: ReopeningServer
    private let ssh: LoopbackSSHServer
    private let knownHosts: URL

    convenience init(_ connections: RecordedConnection..., isReadOnly: Bool = false, recordHistory: Bool = false) async throws {
        try await self.init(all: connections, isReadOnly: isReadOnly, recordHistory: recordHistory)
    }

    init(all connections: [RecordedConnection], isReadOnly: Bool = false, recordHistory: Bool = false) async throws {
        knownHosts = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
        ssh = try await LoopbackSSHServer.start()
        server = ReopeningServer(connections)
        manager = ConnectionManager(knownHosts: KnownHostsStore(fileURL: knownHosts)) { _ in ReopeningDriver.self }
        var config = ConnectionConfig(
            driver: .mysql, name: server.name, host: "db.test", port: 3306, username: "app", database: "shop",
            ssh: SSHConfig(
                host: "127.0.0.1", port: ssh.port,
                username: LoopbackSSHServer.username, password: LoopbackSSHServer.password, acceptsNewHostKeys: true))
        config.isReadOnly = isReadOnly
        session = try await manager.open(config, profileID: UUID(), recordHistory: recordHistory)
    }

    var tunnel: SSHTunnel { session.tunnel! }

    /// Returns once the tunnel has noticed. Nothing answers it any more.
    func drop() async throws {
        await ssh.close()
        try await until { [tunnel] in !tunnel.isConnected }
    }

    func run(_ sql: String) async throws {
        for try await _ in QueryService.execute(sql, on: session) {}
    }

    /// The error `sql` ends with, nil when it runs.
    func failure(_ sql: String) async -> DriverError? {
        do {
            try await run(sql)
            return nil
        } catch {
            return error as? DriverError ?? .queryFailed(message: "\(error)", code: nil)
        }
    }

    func close() async {
        await manager.closeAll()
        await ssh.close()
        try? FileManager.default.removeItem(at: knownHosts)
    }
}

/// What a run tells the history about the user's transaction.
private final class TransactionEnds: QueryHistorySink, @unchecked Sendable {
    private let lock = NSLock()
    private var told: [String] = []
    var all: [String] { lock.withLock { told } }
    func record(_ statement: ExecutedStatement) {}
    func transactionEnded(sessionID _: UUID, isSaved: Bool) { lock.withLock { told.append(isSaved ? "saved" : "undone") } }
    func transactionEndedUnknown(sessionID _: UUID) { lock.withLock { told.append("unknown") } }
}

private func isNotSent(_ error: DriverError?, _ expected: DriverError.NotSentReason) -> Bool {
    guard case .notSent(let reason)? = error else { return false }
    return reason == expected
}

/// Approves every write after `meanwhile`, which runs while the question is
/// open.
private struct ApprovesAfterwards: WritePrompter {
    let meanwhile: @Sendable () async -> Void

    func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        await meanwhile()
        return .approved(typed: prompt.expectedTypedName)
    }
}

/// A connection that completes every statement except the ones that ask
/// whether a transaction is open.
private func connection(_ replies: RecordedConnection.Reply..., held: HeldStatement? = nil) -> RecordedConnection {
    RecordedConnection(
        matching: .contains, replies: [.noTransactionIsOpen(MySQLDialect().transactions)] + replies,
        hold: held?.hold)
}

/// What a session does when its SSH connection drops and comes back. The
/// session is given its new connection by hand here, although the tunnel
/// stays down: only `reopen` is looked at, which the tunnel's return calls.
@Suite("Session reopening", .timeLimit(.minutes(5)))
struct SessionReopeningTests {
    /// The driver only sees its connection end, so the reason comes from the
    /// SSH server, also in Test Connection.
    @Test func aDatabaseTheSSHServerDoesNotReachIsNamed() async throws {
        let knownHosts = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
        let ssh = try await LoopbackSSHServer.start(unansweredRoutes: ["db.test:3306": .zero])
        let manager = ConnectionManager(knownHosts: KnownHostsStore(fileURL: knownHosts)) { _ in MySQLDriver.self }
        let config = ConnectionConfig(
            driver: .mysql, name: "refused", host: "db.test", port: 3306, username: "app", database: "shop",
            ssh: SSHConfig(
                host: "127.0.0.1", port: ssh.port,
                username: LoopbackSSHServer.username, password: LoopbackSSHServer.password, acceptsNewHostKeys: true))
        let reason = "the server could not connect to db.test:3306"
        var shown = ""
        do {
            _ = try await manager.open(config, recordHistory: false)
        } catch {
            shown = error.localizedDescription
        }
        #expect(shown.contains(reason))
        let report = await manager.testReport(config)
        #expect(report.errorMessage?.contains(reason) == true)
        await ssh.close()
        try? FileManager.default.removeItem(at: knownHosts)
    }

    @Test func aStatementGivenWhileTheTunnelIsDownIsNotSent() async throws {
        let first = connection()
        let dropped = try await DroppableSession(first)
        try await dropped.drop()
        #expect(isNotSent(await dropped.failure("DELETE FROM t WHERE id = 1"), .connectionDown))
        #expect(isNotSent(await dropped.failure("SELECT 1"), .connectionDown))
        #expect(first.statements.isEmpty)
        await dropped.close()
    }

    /// Whatever the driver says of the lost connection, a read is reported as
    /// interrupted and a write as having an unknown outcome, and neither is
    /// sent to the new connection.
    @Test(arguments: [("SELECT slow FROM t", false), ("UPDATE t SET slow = 1 WHERE id = 1", true)])
    func aStatementThatRanIsReportedAndNeverSentAgain(_ sql: String, isWrite: Bool) async throws {
        let held = HeldStatement("slow")
        let first = connection(.fails("slow", with: DriverError.queryFailed(message: "read ECONNRESET", code: nil)), held: held)
        let second = connection()
        let dropped = try await DroppableSession(first, second)
        let running = Task { await dropped.failure(sql) }
        try await until { first.statements.contains { $0.contains("slow") } }
        try await dropped.drop()
        _ = dropped.session.suspend()
        held.release()

        let error = try #require(await running.value)
        #expect(error.isWriteOutcomeUnknown == isWrite)
        if !isWrite { #expect(error.localizedDescription == DriverError.interrupted.localizedDescription) }
        // The advice to connect again would be wrong, and so would a fix of
        // the statement.
        #expect(!QueryFailure(error).isConnectionLost)
        #expect(QueryFailure(error).isAboutConnection)
        try await dropped.manager.reopen(dropped.session)
        #expect(!second.statements.contains { $0.contains("slow") })
        await dropped.close()
    }

    /// The error can arrive when the connection is back already, and SQL
    /// Server's driver says `notConnected` of statements it had sent too.
    @Test(arguments: [DriverError.notConnected, .queryFailed(message: "read ECONNRESET", code: nil)])
    func aWriteWhoseErrorComesAfterTheReturnHasAnUnknownOutcome(_ late: DriverError) async throws {
        let held = HeldStatement("slow")
        let first = connection(.fails("slow", with: late), held: held)
        let second = connection()
        let dropped = try await DroppableSession(first, second)
        let running = Task { await dropped.failure("UPDATE t SET slow = 1 WHERE id = 1") }
        try await until { first.statements.contains { $0.contains("slow") } }
        _ = dropped.session.suspend()
        try await dropped.manager.reopen(dropped.session)
        held.release()

        let error = try #require(await running.value)
        #expect(error.isWriteOutcomeUnknown)
        #expect(second.statementsWithoutProbe.isEmpty)
        await dropped.close()
    }

    /// The session's value stays the same, and so do its configuration and
    /// its identity; the driver dials the socket it dialed before.
    @Test func theSameSessionGoesOnWithANewConnection() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        let copy = dropped.session.requiring(database: "shop")
        _ = dropped.session.suspend()
        try await dropped.manager.reopen(dropped.session)
        #expect(dropped.session.connection.id == second.id)
        #expect(copy.connection.id == second.id)
        #expect(copy.gate === dropped.session.gate)
        let sockets = dropped.server.configs.map(\.tunnelSocketPath)
        #expect(sockets.count == 2)
        #expect(Set(sockets) == [dropped.tunnel.localSocketPath])
        #expect(dropped.server.configs.allSatisfy { $0.host == "127.0.0.1" })
        try await dropped.run("SELECT 1")
        #expect(first.statements.isEmpty)
        #expect(second.statements.contains { $0.contains("SELECT 1") })
        await dropped.close()
    }

    // MARK: Read-only mode

    /// The driver sets the mode while it connects, so before anything else is
    /// sent.
    @Test func aConnectionThatWasReadOnlyComesBackReadOnly() async throws {
        let dropped = try await DroppableSession(connection(), connection(), isReadOnly: true)
        _ = dropped.session.suspend()
        try await dropped.manager.reopen(dropped.session)
        #expect(dropped.server.configs.map(\.isReadOnly) == [true, true])
        #expect(dropped.session.isConnectedReadOnly)
        await dropped.close()
    }

    /// The session's configuration still says how it was opened.
    @Test func aModeTurnedOnLaterCountsForTheNextConnection() async throws {
        let dropped = try await DroppableSession(connection(), connection())
        dropped.session.tightenProtection(by: ConnectionProtection(isReadOnly: true))
        #expect(!dropped.session.isConnectedReadOnly)
        _ = dropped.session.suspend()
        try await dropped.manager.reopen(dropped.session)
        #expect(!dropped.session.config.isReadOnly)
        #expect(dropped.server.configs.map(\.isReadOnly) == [false, true])
        #expect(dropped.session.isConnectedReadOnly)
        await dropped.close()
    }

    /// The connection being set up is not used, since its server would take
    /// writes.
    @Test func aModeTurnedOnDuringTheReopeningCounts() async throws {
        let held = HeldStatement("USE stock")
        let (first, second, third) = (connection(), connection(held: held), connection())
        let dropped = try await DroppableSession(first, second, third)
        first.announceDatabase("stock")
        try await dropped.run("USE stock")
        _ = dropped.session.suspend()
        let reopening = Task { try await dropped.manager.reopen(dropped.session) }
        try await until { second.statementsWithoutProbe == ["USE stock"] }
        dropped.session.tightenProtection(by: ConnectionProtection(isReadOnly: true))
        held.release()
        try await reopening.value
        #expect(dropped.server.configs.map(\.isReadOnly) == [false, false, true])
        #expect(dropped.session.connection.id == third.id)
        #expect(third.statementsWithoutProbe == ["USE stock"])
        await dropped.close()
    }

    /// The first statement after a lost transaction may have been written
    /// for it. It is held back once, and the same statement runs when it is
    /// given again.
    @Test func theStatementAfterALostTransactionIsHeldBackOnce() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        try await dropped.run("BEGIN")
        try await dropped.run("SELECT 1")
        let loss = dropped.session.suspend()
        #expect(loss.hadTransaction)
        #expect(SessionStateTracker.shared.openTransactionOrigin(for: dropped.session.id) == nil)
        try await dropped.manager.reopen(dropped.session)

        // A read the user did not ask for tells nobody, so it takes nothing.
        for try await _ in QueryService.execute("SELECT 2", on: dropped.session, recordHistory: false, isBackground: true) {}
        let update = "UPDATE t SET a = 1 WHERE id = 1"
        #expect(isNotSent(await dropped.failure(update), .transactionLost))
        #expect(!second.statements.contains(update))
        #expect(await dropped.failure(update) == nil)
        #expect(second.statements.contains(update))
        await dropped.close()
    }

    /// In manual mode the app opens a transaction before the next statement,
    /// which would hide that the earlier one is gone.
    @MainActor
    @Test func manualModeOpensNoTransactionInPlaceOfALostOne() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        let transaction = TransactionController(session: dropped.session)
        transaction.autoCommit = false
        #expect(await transaction.beginIfNeeded(session: dropped.session))
        #expect(transaction.isActive)
        _ = dropped.session.suspend()
        #expect(!transaction.isActive)
        try await dropped.manager.reopen(dropped.session)

        #expect(await !transaction.beginIfNeeded(session: dropped.session))
        #expect(transaction.lastError == DriverError.notSent(.transactionLost).localizedDescription)
        #expect(second.statements.isEmpty)
        #expect(await transaction.beginIfNeeded(session: dropped.session))
        #expect(transaction.isActive)
        await dropped.close()
    }

    @Test func theDatabaseAndTheCharacterSetComeBackAndOtherSettingsAreNamed() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        first.announceDatabase("stock")
        try await dropped.run("USE stock")
        try await dropped.run("SET NAMES utf8mb4")
        try await dropped.run("SET SESSION sql_mode = 'ANSI'")
        let loss = dropped.session.suspend()
        #expect(loss == SessionLoss(settings: ["sql_mode"]))

        try await dropped.manager.reopen(dropped.session)
        #expect(second.statementsWithoutProbe == ["USE stock", "SET NAMES utf8mb4"])
        // What was put back has to survive the next drop too.
        #expect(dropped.session.suspend().isNothing)
        await dropped.close()
    }

    /// Without its database the session would run the next statement in the
    /// one of the profile.
    @Test func aDatabaseThatCannotBeChosenKeepsTheSessionClosed() async throws {
        let first = connection()
        let second = connection(.fails("USE stock", with: DriverError.queryFailed(message: "Unknown database", code: 1049)))
        let dropped = try await DroppableSession(first, second)
        first.announceDatabase("stock")
        try await dropped.run("USE stock")
        _ = dropped.session.suspend()
        await #expect(throws: DriverError.self) { try await dropped.manager.reopen(dropped.session) }
        #expect(isNotSent(await dropped.failure("DELETE FROM t WHERE id = 1"), .connectionDown))
        #expect(second.statementsWithoutProbe == ["USE stock"])
        await dropped.close()
    }

    /// Without these settings the next statement would change something else
    /// than it was written for.
    @Test func theStatementAfterADecisiveSettingWasLostIsHeldBackOnce() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        try await dropped.run("SET @id = 5")
        try await dropped.run("SET SESSION wait_timeout = 60")
        #expect(dropped.session.suspend() == SessionLoss(settings: ["@id", "wait_timeout"]))
        try await dropped.manager.reopen(dropped.session)

        let update = "UPDATE t SET a = 1 WHERE id = @id"
        #expect(isNotSent(await dropped.failure(update), .settingsLost(["@id"])))
        #expect(second.statementsWithoutProbe.isEmpty)
        #expect(await dropped.failure(update) == nil)
        #expect(second.statementsWithoutProbe == [update])
        await dropped.close()
    }

    /// The statement would change the permanent table of that name.
    @Test func theStatementAfterALostTemporaryTableIsHeldBackOnce() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        try await dropped.run("CREATE TEMPORARY TABLE orders AS SELECT * FROM orders")
        #expect(dropped.session.suspend() == SessionLoss(hadOtherState: true))
        try await dropped.manager.reopen(dropped.session)

        let update = "UPDATE orders SET paid = 0 WHERE id = 1"
        #expect(isNotSent(await dropped.failure(update), .temporaryStateLost))
        #expect(second.statementsWithoutProbe.isEmpty)
        #expect(await dropped.failure(update) == nil)
        #expect(second.statementsWithoutProbe == [update])
        await dropped.close()
    }

    /// Edits of a grid go another way than a statement of the editor.
    @Test func editsAfterALostTemporaryTableAreHeldBackOnce() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        try await dropped.run("CREATE TEMPORARY TABLE orders AS SELECT * FROM orders")
        _ = dropped.session.suspend()
        try await dropped.manager.reopen(dropped.session)

        let update = "UPDATE orders SET paid = 0 WHERE id = 1"
        let error = await #expect(throws: DriverError.self) {
            _ = try await TransactionScope.run([update], on: dropped.session)
        }
        #expect(isNotSent(error, .temporaryStateLost))
        #expect(second.statements.isEmpty)
        #expect(try await TransactionScope.run([update], on: dropped.session) == 1)
        #expect(second.statementsWithoutProbe == ["START TRANSACTION", update, "COMMIT"])
        await dropped.close()
    }

    // MARK: Files

    /// Runs `script` without a transaction and past failed statements.
    private func runFile(_ script: String, on session: Session) async throws -> SQLScriptRunner.Report {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-file-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(script.utf8).write(to: file)
        return try await SQLScriptRunner.run(file, on: session, options: .init(stopOnError: false), presenter: nil)
    }

    /// The new connection has none of what the file had set before, so the
    /// rest could go to another schema. The answer of the statement that ran
    /// can arrive when the session is back already, and can be a good one.
    @Test(arguments: [true, false])
    func aFileStopsAtALostConnection(statementFails: Bool) async throws {
        let held = HeldStatement("VALUES (2)")
        let lost = RecordedConnection.Reply.fails("VALUES (2)", with: DriverError.connectionLost("reset by peer"))
        let first = statementFails ? connection(lost, held: held) : connection(held: held)
        let second = connection()
        let dropped = try await DroppableSession(first, second)
        let session = dropped.session
        let running = Task {
            try await runFile(
                "SET IDENTITY_INSERT t ON;\nINSERT INTO t VALUES (2);\nINSERT INTO t VALUES (3);\n", on: session)
        }
        try await until { first.statements.contains { $0.contains("VALUES (2)") } }
        _ = session.suspend()
        try await dropped.manager.reopen(session)
        held.release()

        let report = try await running.value
        #expect(report.lostConnection)
        #expect(!report.reachedEnd)
        #expect(report.stoppedBy?.line == (statementFails ? 2 : 3))
        #expect(report.lastLine == (statementFails ? 1 : 2))
        #expect(report.kept == report.succeeded)
        // Nor is a setting put back that this connection never had.
        #expect(second.statementsWithoutProbe.isEmpty)
        await dropped.close()
    }

    /// Without a transaction of its own the file has no BEGIN to hold back.
    @Test func aFileAfterALostTransactionIsHeldBackOnce() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        try await dropped.run("BEGIN")
        _ = dropped.session.suspend()
        try await dropped.manager.reopen(dropped.session)

        let script = "INSERT INTO t VALUES (1);\nINSERT INTO t VALUES (2);\n"
        let refused = try await runFile(script, on: dropped.session)
        #expect(isNotSent(refused.transactionError as? DriverError, .transactionLost))
        #expect(refused.succeeded == 0)
        #expect(second.statementsWithoutProbe.isEmpty)
        #expect(try await runFile(script, on: dropped.session).isComplete)
        #expect(second.statementsWithoutProbe == ["INSERT INTO t VALUES (1)", "INSERT INTO t VALUES (2)"])
        await dropped.close()
    }

    /// What another window is told of the loss does not let the file run.
    @Test func aFileConfirmedForALostConnectionIsNotRun() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        let session = dropped.session
        try await dropped.run("BEGIN")
        session.tightenProtection(by: ConnectionProtection(confirmation: .everyWrite))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-file-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("INSERT INTO t VALUES (1);\n".utf8).write(to: file)
        let prompter = ApprovesAfterwards {
            _ = session.suspend()
            try? await dropped.manager.reopen(session)
            #expect(isNotSent(await dropped.failure("SELECT 1"), .transactionLost))
        }
        let error = await #expect(throws: DriverError.self) {
            try await SQLScriptRunner.run(file, on: session, options: .init(stopOnError: true), presenter: prompter)
        }
        #expect(isNotSent(error, .connectionDown))
        #expect(second.statementsWithoutProbe.isEmpty)
        await dropped.close()
    }

    /// Others can work between two statements of a file, and it waits for
    /// nobody either.
    @Test func aRunKeepsNobodyWaiting() async throws {
        let gate = SessionGate()
        let run = try gate.enterRun(.script)
        #expect(gate.isFree)
        let other = try await gate.enter(.edits, alone: true)
        #expect(other != nil)
        #expect(try gate.enterRun(.script) !== run)
        gate.suspend(with: .notSent(.connectionDown))
        #expect(run.isLost)
        gate.resume(refusingNext: [])
        run.leave()
        #expect(!run.isLost)
        #expect(gate.isFree)
        other?.leave()
    }

    /// The person is asked about a run before anything is sent, and nobody
    /// may have to wait for the answer.
    @Test func aRunIsTiedToItsConnectionWhileNobodyWaits() async throws {
        let gate = SessionGate()
        let tie = gate.tieRun(.script)
        #expect(gate.isFree)
        let other = try await gate.enter(.edits, alone: true)
        #expect(other != nil)
        other?.leave()
        gate.suspend(with: .notSent(.connectionDown))
        #expect(tie.isLost)
        let without = gate.tieRun(.script)
        #expect(without.isLost)
        without.leave()
        gate.resume(refusingNext: [.transactionLost])

        // What the session has to say comes first, and once.
        for reason in [DriverError.NotSentReason.transactionLost, .connectionDown, .connectionDown] {
            let error = await #expect(throws: DriverError.self) {
                try await SessionGate.$held.withValue([tie]) {
                    _ = try await gate.enter(.statement, alone: false, followsTransaction: true)
                }
            }
            #expect(isNotSent(error, reason))
        }
        tie.leave()
        #expect(!tie.isLost && gate.isFree)
        let next = try await gate.enter(.statement, alone: false, followsTransaction: true)
        #expect(next != nil)
        next?.leave()
    }

    /// The connection is replaced between two statements of a run, as while a
    /// plan is read, and another window is told what was lost.
    @Test func theRestOfARunIsNotSentToAnotherConnection() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        let session = dropped.session
        func failure(_ sql: String, of run: RunConnection) async -> DriverError? {
            let events = run.start { QueryService.execute(sql, on: session) }
            do {
                for try await _ in events {}
                return nil
            } catch {
                return error as? DriverError ?? .queryFailed(message: "\(error)", code: nil)
            }
        }
        let run = session.tieRun()
        let begun = await failure("BEGIN", of: run)
        #expect(begun == nil)
        _ = session.suspend()
        try await dropped.manager.reopen(session)
        #expect(isNotSent(await dropped.failure("SELECT 1"), .transactionLost))
        #expect(isNotSent(await failure("DELETE FROM t WHERE id = 1", of: run), .connectionDown))
        #expect(second.statementsWithoutProbe.isEmpty)
        let refusal = #expect(throws: DriverError.self) { try run.requirePresent() }
        #expect(isNotSent(refusal, .connectionDown))
        run.end()

        let next = session.tieRun()
        try next.requirePresent()
        let again = await failure("DELETE FROM t WHERE id = 1", of: next)
        #expect(again == nil)
        next.end()
        #expect(second.statementsWithoutProbe == ["DELETE FROM t WHERE id = 1"])
        await dropped.close()
    }

    /// Nothing waits for a turn there, and the run is refused all the same.
    @Test func aRunIsTiedOnAnEngineWithoutTransactionsToo() async throws {
        let recorded = RecordedConnection(matching: .contains)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .mysql, name: "recorded"),
            connection: recorded, capabilities: Capabilities(transactions: false), dialect: MySQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        let run = session.tieRun()
        _ = session.suspend()
        session.gate.resume(refusingNext: [])
        let events = run.start { QueryService.execute("DELETE FROM t WHERE id = 1", on: session) }
        let error = await #expect(throws: DriverError.self) {
            for try await _ in events {}
        }
        #expect(isNotSent(error, .connectionDown))
        #expect(recorded.statements.isEmpty)
        run.end()
    }

    /// The statement that sets it again is what the person was asked for.
    @Test func settingADecisiveSettingAgainHoldsNothingBack() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        try await dropped.run("SET @id = 5")
        _ = dropped.session.suspend()
        try await dropped.manager.reopen(dropped.session)
        #expect(await dropped.failure("SET @id = 5") == nil)
        #expect(await dropped.failure("UPDATE t SET a = 1 WHERE id = @id") == nil)
        #expect(second.statementsWithoutProbe.count == 2)
        await dropped.close()
    }

    @Test func aSettingThatDecidesNoWriteHoldsNothingBack() async throws {
        let (first, second) = (connection(), connection())
        let dropped = try await DroppableSession(first, second)
        try await dropped.run("SET SESSION wait_timeout = 60")
        _ = dropped.session.suspend()
        try await dropped.manager.reopen(dropped.session)
        #expect(await dropped.failure("UPDATE t SET a = 1 WHERE id = 1") == nil)
        await dropped.close()
    }

    @Test func aFailedReopeningKeepsWhatWasLostForTheNextTry() async throws {
        let dropped = try await DroppableSession(connection())
        try await dropped.run("BEGIN")
        #expect(dropped.session.suspend().hadTransaction)
        await #expect(throws: DriverError.self) { try await dropped.manager.reopen(dropped.session) }
        #expect(dropped.session.suspend().hadTransaction)
        await dropped.close()
    }

    /// The connection can drop again before anybody has run a statement, and
    /// often does on a poor network.
    @Test func aSecondDropDoesNotForgetALostTransaction() async throws {
        let (first, second, third) = (connection(), connection(), connection())
        let dropped = try await DroppableSession(first, second, third)
        try await dropped.run("BEGIN")
        #expect(dropped.session.suspend().hadTransaction)
        try await dropped.manager.reopen(dropped.session)
        _ = dropped.session.suspend()
        try await dropped.manager.reopen(dropped.session)

        let update = "UPDATE t SET a = 1 WHERE id = 1"
        #expect(isNotSent(await dropped.failure(update), .transactionLost))
        #expect(third.statementsWithoutProbe.isEmpty)
        #expect(await dropped.failure(update) == nil)
        #expect(third.statementsWithoutProbe == [update])
        await dropped.close()
    }

    /// The server may have committed. Whichever is heard of first, the
    /// COMMIT's failure or the end of the connection, nothing says that the
    /// work was not saved.
    @MainActor
    @Test(arguments: [true, false])
    func aCommitWithoutAnAnswerIsNeverCalledNotSaved(failureComesFirst: Bool) async throws {
        let held = HeldStatement("COMMIT")
        let first = connection(.fails("COMMIT", with: DriverError.connectionLost("reset by peer")), held: held)
        let second = connection()
        let dropped = try await DroppableSession(first, second)
        let session = dropped.session
        let transaction = TransactionController(session: session)
        transaction.autoCommit = false
        #expect(await transaction.beginIfNeeded(session: session))
        let committing = Task { await transaction.commit(session: session) }
        try await until { first.statements.contains("COMMIT") }
        let loss: SessionLoss
        if failureComesFirst {
            held.release()
            #expect(await !committing.value)
            loss = session.suspend()
        } else {
            loss = session.suspend()
            held.release()
            #expect(await !committing.value)
        }
        // The controller hears of the loss in a task on this actor.
        await Task { @MainActor in }.value
        #expect(loss == SessionLoss(commitUnanswered: true))
        #expect(transaction.lastError == DriverError.writeOutcomeUnknown.localizedDescription)
        #expect(!transaction.isActive)

        try await dropped.manager.reopen(session)
        let update = "UPDATE t SET a = a - 1"
        let refusal = try #require(await dropped.failure(update))
        #expect(isNotSent(refusal, .commitUnanswered))
        #expect(second.statementsWithoutProbe.isEmpty)
        #expect(await dropped.failure(update) == nil)
        await dropped.close()
    }

    /// A COMMIT that hangs on a dead network is cancelled by hand before
    /// anybody hears that the connection is gone. A statement the server
    /// answers afterwards shows that it was not.
    @Test(arguments: [true, false])
    func aCancelledCommitStaysInDoubtUntilTheServerAnswers(answersAfterwards: Bool) async throws {
        let held = HeldStatement("COMMIT")
        let first = connection(held: held)
        let dropped = try await DroppableSession(first)
        try await dropped.run("BEGIN")
        let committing = Task { await dropped.failure("COMMIT") }
        try await until { first.statements.contains("COMMIT") }
        committing.cancel()
        _ = await committing.value
        if answersAfterwards { #expect(await dropped.failure("SELECT 1") == nil) }
        #expect(dropped.session.suspend().commitUnanswered != answersAfterwards)
        await dropped.close()
    }

    /// The driver sends one statement after the other, so the answer to a
    /// long read says nothing about what waited behind it.
    @Test(arguments: [
        ("COMMIT", SessionLoss(commitUnanswered: true), DriverError.NotSentReason.commitUnanswered),
        ("USE stock", SessionLoss(hadTransaction: true, databaseInDoubt: true), .transactionLost),
    ])
    func theAnswerToAnotherStatementSettlesNothing(
        sql: String, expected: SessionLoss, reason: DriverError.NotSentReason
    ) async throws {
        let (read, last) = (HeldStatement("slow"), HeldStatement(sql))
        let first = RecordedConnection(
            matching: .contains,
            replies: [
                .noTransactionIsOpen(MySQLDialect().transactions),
                .fails(sql, with: DriverError.connectionLost("reset by peer")),
            ],
            hold: { statement in
                await read.hold(statement)
                await last.hold(statement)
            })
        let second = connection()
        let dropped = try await DroppableSession(first, second)
        first.announceDatabase("shop")
        try await dropped.run("BEGIN")
        let reading = Task { await dropped.failure("SELECT slow FROM t") }
        try await until { first.statements.contains { $0.contains("slow") } }
        let ending = Task { await dropped.failure(sql) }
        try await until { first.statements.contains(sql) }
        read.release()
        #expect(await reading.value == nil)

        #expect(dropped.session.suspend() == expected)
        last.release()
        let error = try #require(await ending.value)
        #expect(error.isWriteOutcomeUnknown)
        try await dropped.manager.reopen(dropped.session)
        #expect(isNotSent(await dropped.failure("UPDATE t SET a = 1 WHERE id = 1"), reason))
        #expect(second.statementsWithoutProbe.isEmpty)
        await dropped.close()
    }

    /// Whatever the order in which statements are sent, answered and given up.
    @Test func anAnswerSettlesOnlyWhatTheServerHadDealtWith() {
        var unanswered = UnansweredStatements()
        let commit = unanswered.send(mayCommit: true, maySwitch: false)
        let beside = unanswered.send(mayCommit: false, maySwitch: false)
        unanswered.end(beside, isAnswered: true, tellsDatabase: true)
        #expect(unanswered.mayCommit)
        let sentBefore = unanswered.send(mayCommit: false, maySwitch: false)
        unanswered.end(commit, isAnswered: false, tellsDatabase: false)
        unanswered.end(sentBefore, isAnswered: true, tellsDatabase: true)
        #expect(unanswered.mayCommit)
        let sentAfter = unanswered.send(mayCommit: false, maySwitch: false)
        unanswered.end(sentAfter, isAnswered: true, tellsDatabase: true)
        #expect(!unanswered.mayCommit)

        // An answer that does not name the database leaves that open.
        let use = unanswered.send(mayCommit: false, maySwitch: true)
        unanswered.end(use, isAnswered: true, tellsDatabase: false)
        #expect(unanswered.maySwitch)
        let next = unanswered.send(mayCommit: false, maySwitch: false)
        unanswered.end(next, isAnswered: true, tellsDatabase: true)
        #expect(!unanswered.maySwitch)
    }

    /// SQL Server stays in the database a batch chose before it failed.
    @Test func aDatabaseChosenByAFailedBatchComesBack() async throws {
        let batch = "USE stock; SELECT 1/0"
        let (first, second) = (connection(.fails(batch)), connection())
        let dropped = try await DroppableSession(first, second)
        first.announceDatabase("stock")
        #expect(await dropped.failure(batch) != nil)
        _ = dropped.session.suspend()
        try await dropped.manager.reopen(dropped.session)
        #expect(second.statementsWithoutProbe == ["USE stock"])
        await dropped.close()
    }

    /// Nobody knows which database the session was in when its USE got no
    /// answer, so the next statement is held back once.
    @Test func theStatementAfterAnUnansweredUseIsHeldBackOnce() async throws {
        let held = HeldStatement("USE stock")
        let first = connection(.fails("USE stock", with: DriverError.connectionLost("reset by peer")), held: held)
        let second = connection()
        let dropped = try await DroppableSession(first, second)
        let running = Task { await dropped.failure("USE stock") }
        try await until { first.statements.contains("USE stock") }
        let loss = dropped.session.suspend()
        held.release()
        #expect(await running.value != nil)
        #expect(loss == SessionLoss(databaseInDoubt: true))
        try await dropped.manager.reopen(dropped.session)

        let update = "UPDATE t SET a = 1 WHERE id = 1"
        #expect(isNotSent(await dropped.failure(update), .databaseInDoubt))
        #expect(second.statementsWithoutProbe.isEmpty)
        #expect(await dropped.failure(update) == nil)
        await dropped.close()
    }

    /// The tracker has forgotten the transaction by the time the statement
    /// fails, which looks like a COMMIT.
    @Test(arguments: ["UPDATE t SET a = 1 WHERE id = 1", "SELECT a FROM t WHERE id = 1"])
    func aStatementCutOffDoesNotCallItsTransactionSaved(_ sql: String) async throws {
        let held = HeldStatement("id = 1")
        let first = connection(.fails("id = 1", with: DriverError.connectionLost("reset by peer")), held: held)
        let dropped = try await DroppableSession(first, recordHistory: true)
        let session = dropped.session, ends = TransactionEnds()
        try await dropped.run("BEGIN")
        let running = Task {
            for try await _ in QueryService.execute(sql, on: session, history: ends) {}
        }
        try await until { first.statements.contains { $0.contains("id = 1") } }
        #expect(session.suspend().hadTransaction)
        held.release()
        await #expect(throws: DriverError.self) { try await running.value }
        #expect(ends.all == ["unknown"])
        await dropped.close()
    }

    /// Told at the loss, and again before anything runs on the new
    /// connection: a statement that had ended just before the loss can enter
    /// the history after it.
    @Test func theHistoryIsToldOfALossBeforeTheSessionGoesOn() async throws {
        let dropped = try await DroppableSession(all: (0...50).map { _ in connection() }, recordHistory: true)
        let session = dropped.session, ends = RecordedHistory.Ends(of: session)
        _ = try await RecordedHistory.statements(of: session, ends: ends) {
            ends.clear()
            _ = session.suspend()
            try await dropped.manager.reopen(session)
        }
        #expect(ends.all == [nil, nil])
        await dropped.close()
    }

    /// The server answered, so nothing about the connection is to be told.
    @Test func anAnswerThatLeavesTheOutcomeOpenStaysAsItIs() async throws {
        let dropped = try await DroppableSession(connection())
        let answer = DriverError.writeOutcomeUnknownAfterServerError
        let error = dropped.session.tunnel.interruption(of: answer, isWrite: true, wasLost: true)
        #expect(error.isAnsweredWithUnknownOutcome)
        await dropped.close()
    }

    /// Each reason is told once, and a further loss adds only what is new.
    @Test func everyReasonToHoldAStatementBackIsToldOnce() async throws {
        let gate = SessionGate()
        for reasons: [DriverError.NotSentReason] in [[.commitUnanswered], [], [.commitUnanswered, .databaseInDoubt]] {
            gate.suspend(with: .notSent(.connectionDown))
            gate.resume(refusingNext: reasons)
        }
        for reason in [DriverError.NotSentReason.commitUnanswered, .databaseInDoubt] {
            let error = await #expect(throws: DriverError.self) {
                _ = try await gate.enter(.statement, alone: false, followsTransaction: true)
            }
            #expect(isNotSent(error, reason))
        }
        #expect(try await gate.enter(.statement, alone: false, followsTransaction: true) != nil)
    }

    /// The settings of several losses are told in one go, without the ones
    /// that were set again.
    @Test func lostSettingsAreToldTogether() async throws {
        let gate = SessionGate()
        for names in [["role"], ["search_path", "role"], ["@id"]] {
            gate.suspend(with: .notSent(.connectionDown))
            gate.resume(refusingNext: [.settingsLost(names)])
        }
        #expect(gate.holdsBackForSettings)
        let setting = try await gate.enter(
            .statement, alone: false, followsTransaction: true, settingAgain: ["role"], onlySets: true)
        #expect(setting != nil)
        setting?.leave()
        gate.settle(settings: ["role"])
        let error = await #expect(throws: DriverError.self) {
            _ = try await gate.enter(.statement, alone: false, followsTransaction: true)
        }
        #expect(isNotSent(error, .settingsLost(["search_path", "@id"])))
        #expect(!gate.holdsBackForSettings)
    }

    /// One setting does not answer for the others in a text that also writes.
    @Test func aTextThatWritesHasToSetEverythingThatWasLost() async throws {
        let gate = SessionGate()
        gate.suspend(with: .notSent(.connectionDown))
        gate.resume(refusingNext: [.settingsLost(["ROWCOUNT", "XACT_ABORT"])])
        let whole = try await gate.enter(
            .statement, alone: false, followsTransaction: true, settingAgain: ["XACT_ABORT", "ROWCOUNT"])
        #expect(whole != nil)
        whole?.leave()
        let error = await #expect(throws: DriverError.self) {
            _ = try await gate.enter(
                .statement, alone: false, followsTransaction: true, settingAgain: ["XACT_ABORT"])
        }
        #expect(isNotSent(error, .settingsLost(["ROWCOUNT", "XACT_ABORT"])))
    }

    @Test(arguments: [
        (DriverID.sqlserver, "SET XACT_ABORT ON; SET ROWCOUNT 5", true), (.sqlserver, "SET XACT_ABORT ON SET ROWCOUNT 5", true),
        (.sqlserver, "SET XACT_ABORT ON DELETE FROM t", false), (.sqlserver, "SET XACT_ABORT ON; DELETE FROM t", false),
        (.mysql, "SET @a = 1, sql_mode = 'ANSI'", true), (.mysql, "UPDATE t SET a = 1", false),
        (.postgres, "SET search_path = app", true), (.postgres, "SELECT set_config('role', 'app', false)", false),
    ])
    func aTextThatOnlySetsIsTold(driver: DriverID, sql: String, onlySets: Bool) {
        #expect(SessionSettingReader.onlySets(sql, driver: driver) == onlySets)
    }

    /// A setting that nobody has looked at holds a write back as well.
    @Test(arguments: [
        ("search_path", true), ("session_replication_role", true), ("sql_mode", true), ("app.tenant", true),
        ("FOREIGN_KEY_CHECKS", true), ("time_zone", true), ("ROWCOUNT", true), ("@id", true), ("names", true),
        ("TRANSACTION READ ONLY", true), ("statement_timeout", false), ("LOCK_TIMEOUT", false), ("enable_seqscan", false),
        ("NOCOUNT", false), ("STATISTICS IO", false), ("auto_explain.log_min_duration", false), ("@OLD_SQL_MODE", false),
        ("join_collapse_limit", false), ("cpu_tuple_cost", false), ("max_heap_table_size", false), ("TEXTSIZE", false),
    ])
    func aSettingHoldsAWriteBackUnlessItIsKnownToBeHarmless(name: String, decides: Bool) {
        #expect(SessionSettingReader.decidesWrites(name) == decides)
    }

    /// A ROLLBACK or a read without an answer saved nothing, whatever else
    /// the server did.
    @Test(arguments: [("ROLLBACK", false), ("SELECT 1", false), ("CREATE TABLE u (id int)", true), ("SET autocommit = 1", true)])
    func onlyWhatCanCommitLeavesTheTransactionInDoubt(sql: String, isInDoubt: Bool) async throws {
        let held = HeldStatement(sql)
        let first = connection(.fails(sql, with: DriverError.connectionLost("reset by peer")), held: held)
        let dropped = try await DroppableSession(first)
        try await dropped.run("BEGIN")
        let running = Task { await dropped.failure(sql) }
        try await until { first.statements.contains { $0.contains(sql) } }
        let loss = dropped.session.suspend()
        held.release()
        _ = await running.value
        #expect(loss == SessionLoss(hadTransaction: !isInDoubt, commitUnanswered: isInDoubt))
        await dropped.close()
    }

    /// A question that waited while another window pinned a key.
    @Test func aKeyPinnedAfterTheQuestionIsNotReplaced() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = KnownHostsStore(fileURL: file)
        let new = try #require(SSHHostKeyQuestion(error: DriverError.sshHostKeyUnknown(
            host: "h", port: 22, keyType: "ED25519", fingerprint: "SHA256:two", listed: nil)))
        store.trust(host: "h", port: 22, fingerprint: "SHA256:one")
        SSHTrust.trust(new, in: store)
        #expect(store.storedFingerprint(host: "h", port: 22) == "SHA256:one")
        let changed = try #require(SSHHostKeyQuestion(error: DriverError.sshHostKeyChanged(
            host: "h", port: 22, stored: "SHA256:one", presented: "SHA256:two")))
        SSHTrust.trust(changed, in: store)
        #expect(store.storedFingerprint(host: "h", port: 22) == "SHA256:two")
    }

    @Test func aClosedSessionIsNotReopened() async throws {
        let dropped = try await DroppableSession(connection(), connection())
        await dropped.manager.close(dropped.session.id)
        await #expect(throws: DriverError.self) { try await dropped.manager.reopen(dropped.session) }
        #expect(dropped.server.configs.count == 1)
        await dropped.close()
    }

    // MARK: The gate

    @Test func aLostConnectionEndsEveryWait() async throws {
        let gate = SessionGate()
        let hold = try await gate.enter(.edits, alone: true)
        let waiting = Task { try await gate.enter(.statement, alone: false) }
        try await gate.untilQueued(1)
        gate.suspend(with: .notSent(.connectionDown))
        let error = await #expect(throws: DriverError.self) { _ = try await waiting.value }
        #expect(isNotSent(error, .connectionDown))
        gate.resume(refusingNext: [])
        #expect(gate.isFree)
        // The lost scope ends later, and not at the cost of a new one.
        let next = try await gate.enter(.edits, alone: true)
        hold?.leave()
        #expect(!gate.isFree)
        next?.leave()
        #expect(gate.isFree)
    }

    /// The rest of an import must not go on outside of its transaction.
    @Test func aScopeFromBeforeTheDropDoesNotGoOnAfterIt() async throws {
        let gate = SessionGate()
        let hold = try #require(try await gate.enter(.csvImport, alone: true))
        try await SessionGate.$held.withValue([hold]) {
            let nested = try await gate.enter(.statement, alone: false)
            #expect(nested == nil)
            gate.suspend(with: .notSent(.connectionDown))
            gate.resume(refusingNext: [])
            let error = await #expect(throws: DriverError.self) { _ = try await gate.enter(.statement, alone: false) }
            #expect(isNotSent(error, .connectionDown))
        }
        hold.leave()
        let next = try await gate.enter(.statement, alone: false)
        #expect(next != nil)
        next?.leave()
    }

    // MARK: What is lost

    private func loss(_ driver: DriverID, _ statements: String...) -> SessionLoss { loss(driver, statements) }

    private func loss(_ driver: DriverID, _ statements: [String]) -> SessionLoss {
        let id = UUID()
        let tracker = SessionStateTracker.shared
        for statement in statements { _ = tracker.recordSucceeded(statement, sessionID: id, driver: driver) }
        defer { tracker.forget(sessionID: id) }
        return tracker.loseConnection(sessionID: id, keepsDatabase: false)
    }

    @Test func settingsAreNamedOnceInTheOrderTheyWereSet() {
        #expect(loss(.postgres, "SET statement_timeout = 5", "set search_path to app", "SET statement_timeout = 9").settings
            == ["statement_timeout", "search_path"])
        #expect(loss(.postgres, "SET LOCAL statement_timeout = 5").settings.isEmpty)
        #expect(loss(.sqlserver, "SET ANSI_NULLS OFF").settings == ["ANSI_NULLS"])
    }

    private static let postgresSettings: [([String], [String])] = [
        (["SET search_path = app, public"], ["search_path"]),
        (["SET SCHEMA 'app'"], ["search_path"]),
        (["SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY"], ["TRANSACTION READ ONLY"]),
        (["SET SESSION AUTHORIZATION alice", "SET ROLE reporting"], ["session authorization", "role"]),
        (["SET ROLE reporting", "RESET ROLE"], []),
        (["SET TIME ZONE 'UTC'", "SET timezone TO DEFAULT"], []),
        (["SET app.tenant = '7'", "RESET ALL"], []),
        (["SELECT set_config('app.tenant', '7', false)"], ["app.tenant"]),
        (["SELECT set_config('app.tenant', '7', true)"], []),
        (["SET TRANSACTION READ ONLY", "SET LOCAL work_mem = '1GB'"], []),
    ]

    private static let mySQLSettings: [([String], [String])] = [
        (["SET sql_mode = 'ANSI', time_zone = '+00:00'"], ["sql_mode", "time_zone"]),
        (["SET sql_mode = CONCAT(@@sql_mode, ',ANSI'), time_zone = '+00:00'"], ["sql_mode", "time_zone"]),
        (["SET @a = 1, @`b c` = 2"], ["@a", "@b c"]),
        (["SET GLOBAL max_connections = 5, SESSION wait_timeout = 10"], ["wait_timeout"]),
        (["SET @@global.max_connections = 5"], []),
        (["SET @@session.sql_mode = ''"], ["sql_mode"]),
        (["SET SESSION TRANSACTION READ ONLY"], ["TRANSACTION READ ONLY"]),
        (["SET TRANSACTION READ ONLY"], []),
        (["SET time_zone = '+00:00'", "SET time_zone = DEFAULT"], []),
        (["SELECT MAX(id), 1 INTO @top, @one FROM t"], ["@top", "@one"]),
        (["SELECT @n := 5"], ["@n"]),
        (["SET NAMES latin1"], ["names"]),
        (["SET NAMES latin1", "SET NAMES utf8mb4"], []),
    ]

    private static let transactSQLSettings: [([String], [String])] = [
        (["SET XACT_ABORT ON"], ["XACT_ABORT"]),
        (["SET XACT_ABORT, NOCOUNT ON"], ["XACT_ABORT", "NOCOUNT"]),
        (["SET XACT_ABORT ON", "SET XACT_ABORT OFF"], []),
        (["SET QUOTED_IDENTIFIER, ANSI_NULLS OFF"], ["QUOTED_IDENTIFIER", "ANSI_NULLS"]),
        (["SET ANSI_NULLS OFF", "SET ANSI_NULLS ON"], []),
        (["SET IDENTITY_INSERT dbo.t ON"], ["IDENTITY_INSERT"]),
        (["SET IDENTITY_INSERT dbo.t ON", "SET IDENTITY_INSERT dbo.t OFF"], []),
        (["SET ROWCOUNT 5"], ["ROWCOUNT"]),
        (["SET ROWCOUNT 5", "SET ROWCOUNT 0"], []),
        (["SET LOCK_TIMEOUT 5000", "SET LOCK_TIMEOUT -1"], []),
        (["SET TRANSACTION ISOLATION LEVEL SNAPSHOT"], ["TRANSACTION ISOLATION LEVEL"]),
        (["SET STATISTICS IO, TIME ON"], ["STATISTICS IO", "STATISTICS TIME"]),
        (["EXECUTE AS USER = 'reader'"], ["EXECUTE AS"]),
        (["EXECUTE AS USER = 'reader'", "REVERT"], []),
        (["UPDATE t SET a -= 1", "DECLARE @id INT SET @id = 5"], []),
    ]

    /// By a name the person knows it by, and only while it differs from what
    /// a new connection has.
    @Test func everySettingThatIsLostIsNamed() {
        let engines: [(DriverID, [([String], [String])])] = [
            (.postgres, Self.postgresSettings), (.mysql, Self.mySQLSettings), (.sqlserver, Self.transactSQLSettings),
        ]
        for (driver, cases) in engines {
            for (statements, names) in cases {
                #expect(loss(driver, statements) == SessionLoss(settings: names), "\(statements)")
            }
        }
    }

    /// A backup file changes settings and puts them back at its end.
    @Test func whatABackupPutsBackIsNotLost() {
        let saving = "SET @berry_sql_mode = @@SESSION.sql_mode"
        let changing = "SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO'"
        let puttingBack = "SET SESSION sql_mode = @berry_sql_mode"
        #expect(loss(.mysql, saving, changing, puttingBack).isNothing)
        #expect(loss(.mysql, saving, changing).settings == ["sql_mode"])
        #expect(loss(.mysql, "SET sql_mode = 'ANSI'", saving, changing, puttingBack).settings == ["sql_mode"])

        let path = "SELECT pg_catalog.set_config('search_path', '', false)"
        func copy(_ source: String, to target: String) -> String {
            "SELECT pg_catalog.set_config('\(target)', pg_catalog.current_setting('\(source)'), false)"
        }
        let keeping = copy("search_path", to: "berrydb.search_path")
        let back = copy("berrydb.search_path", to: "search_path")
        #expect(loss(.postgres, keeping, path, back).isNothing)
        #expect(loss(.postgres, keeping, path).settings == ["search_path"])
    }

    @Test func aTemporaryTableIsLostWithoutAName() {
        #expect(loss(.postgres, "CREATE TEMP TABLE t (id int)") == SessionLoss(hadOtherState: true))
        #expect(loss(.postgres, "SELECT 1").isNothing)
    }

    /// A DELETE would otherwise reach the permanent table of that name.
    @Test func aTemporaryTableIsToldOfBesideASetting() {
        #expect(loss(.postgres, "CREATE TEMP TABLE orders (id int)", "SET statement_timeout = 0")
            == SessionLoss(settings: ["statement_timeout"], hadOtherState: true))
    }

    @Test(arguments: [
        (DriverID.postgres, "SELECT pg_advisory_lock(7)"), (.postgres, "PREPARE q AS SELECT 1"),
        (.mysql, "SELECT GET_LOCK('a', 5)"), (.mysql, "LOCK TABLES t READ"), (.mysql, "/*!40101 SET sql_mode = '' */"),
        (.sqlserver, "SELECT * INTO #t FROM orders"),
        (.sqlserver, "EXEC sp_getapplock @Resource = 'a', @LockMode = 'Exclusive', @LockOwner = 'Session'"),
    ])
    func whatHasNoNameIsToldOf(driver: DriverID, sql: String) {
        #expect(loss(driver, sql) == SessionLoss(hadOtherState: true))
    }

    /// These end with their transaction.
    @Test func aLockOfATransactionIsNoStateOfTheSession() {
        #expect(loss(.postgres, "SELECT pg_advisory_xact_lock(7)").isNothing)
    }
}
