import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// Runs without a server. `MySQLLoginStubServer` accepts the login and
/// closes the connection at its first command, so a statement is held
/// just before it would be sent, which is where the driver counts it as
/// running, and a cancel is counted when it goes out to a second
/// connection. `KILL QUERY` ends whatever the connection runs when it
/// arrives (https://dev.mysql.com/doc/refman/8.4/en/kill.html), so a cancel
/// sent for a statement that waits for the connection's turn would end the
/// statement ahead of it.
@Suite("MySQL cancel reaches only the statement it was sent for")
struct MySQLCancelTargetTests {
    private struct Opened {
        let server: MySQLLoginStubServer
        let connection: MySQLDriverConnection
        let gate: StatementGate
    }

    /// A connection whose statements stop at `gate`, and whose cancels are
    /// aimed at a made-up connection ID: the stub never answers the
    /// connect's own `CONNECTION_ID()`.
    private func open(holding held: Set<String>) async throws -> Opened {
        let server = try await MySQLLoginStubServer()
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "cancel-target", host: "127.0.0.1", port: server.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable
        ))
        try await within {
            while await !connection.connectionClosedForTesting {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        connection.pointCancelForTesting(at: 7)
        let gate = StatementGate(holding: held)
        await connection.holdBeforeStatement { await gate.arrive($0) }
        return Opened(server: server, connection: connection, gate: gate)
    }

    private func close(_ opened: Opened) async {
        await opened.gate.releaseAll()
        await opened.connection.close()
        await opened.server.stop()
    }

    /// Drains `sql`'s stream and ignores how it ends: past the gate every
    /// statement fails, because the stub has closed the connection.
    private func run(_ sql: String, on connection: MySQLDriverConnection) -> Task<Void, Never> {
        Task {
            do {
                for try await _ in connection.execute(sql) {}
            } catch {}
        }
    }

    /// Long enough for a statement that does not wait for the turn to reach
    /// the gate. A pass does not depend on it; it only gives a statement
    /// that skips the turn the chance to show it.
    private func settle() async throws {
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    @Test func plainExecuteTakesTheConnectionTurn() async throws {
        let opened = try await open(holding: ["SELECT 1"])
        let first = run("SELECT 1", on: opened.connection)
        try await opened.gate.waitUntilReached("SELECT 1")

        let second = run("SELECT 2", on: opened.connection)
        try await settle()
        let whileFirstRuns = await opened.gate.reached
        await opened.gate.release("SELECT 1")
        _ = try await within { await first.value }
        _ = try await within { await second.value }
        let reached = await opened.gate.reached
        await close(opened)

        #expect(whileFirstRuns == ["SELECT 1"])
        #expect(reached == ["SELECT 1", "SELECT 2"])
    }

    @Test func cancelOfQueuedStatementSendsNoKill() async throws {
        let opened = try await open(holding: ["SELECT 1", "SELECT 2"])
        let first = run("SELECT 1", on: opened.connection)
        try await opened.gate.waitUntilReached("SELECT 1")

        let queued = run("SELECT 2", on: opened.connection)
        try await settle()
        queued.cancel()
        _ = try await within { await queued.value }
        let cancels = opened.connection.cancelsSent
        await opened.gate.release("SELECT 1")
        _ = try await within { await first.value }
        await close(opened)

        #expect(cancels == 0)
    }

    @Test func cancelOfRunningStatementSendsKillQuery() async throws {
        let opened = try await open(holding: ["SELECT 1"])
        let running = run("SELECT 1", on: opened.connection)
        try await opened.gate.waitUntilReached("SELECT 1")

        running.cancel()
        _ = try await within { await running.value }
        let cancels = opened.connection.cancelsSent
        await close(opened)

        #expect(cancels == 1)
    }

    @Test func queuedCancelledStatementPassesTurnWithoutRunning() async throws {
        let opened = try await open(holding: ["SELECT 1"])
        let first = run("SELECT 1", on: opened.connection)
        try await opened.gate.waitUntilReached("SELECT 1")

        let cancelled = run("SELECT 2", on: opened.connection)
        let next = run("SELECT 3", on: opened.connection)
        try await settle()
        cancelled.cancel()
        _ = try await within { await cancelled.value }
        await opened.gate.release("SELECT 1")
        _ = try await within { await first.value }
        _ = try await within { await next.value }
        let reached = await opened.gate.reached
        await close(opened)

        #expect(reached == ["SELECT 1", "SELECT 3"])
    }

    /// Stop in the editor calls `cancelCurrentQuery()` without a stream of
    /// its own; with nothing running there is nothing for it to end.
    @Test func stopWithNothingRunningSendsNoKill() async throws {
        let opened = try await open(holding: [])

        opened.connection.cancelCurrentQuery()
        let cancels = opened.connection.cancelsSent
        await close(opened)

        #expect(cancels == 0)
    }

    @Test func stopReachesTheRunningStatement() async throws {
        let opened = try await open(holding: ["SELECT 1"])
        let running = run("SELECT 1", on: opened.connection)
        try await opened.gate.waitUntilReached("SELECT 1")

        opened.connection.cancelCurrentQuery()
        let cancels = opened.connection.cancelsSent
        await opened.gate.release("SELECT 1")
        _ = try await within { await running.value }
        await close(opened)

        #expect(cancels == 1)
    }

    @Test func theKillNamesTheConnection() {
        #expect(MySQLDriverConnection.killQuery(connectionID: 42) == "KILL QUERY 42")
        #expect(
            MySQLDriverConnection.runningStatementQuery(connectionID: 42)
                == "SELECT LEFT(INFO, \(MySQLDriverConnection.infoLength)) "
                + "FROM information_schema.PROCESSLIST WHERE ID = 42"
        )
    }
}

/// How the server's `INFO` for the connection is matched to the statement
/// the cancel was sent for.
@Suite("MySQL running statement matched by its text")
struct MySQLRunningStatementTests {
    private func statement(_ text: String, binds: Bool = false) -> MySQLRunningStatement {
        MySQLRunningStatement(text: text, hasBinds: binds)
    }

    @Test func theSameTextIsTheStatement() {
        #expect(statement("SELECT SLEEP(3)").isListed(as: "SELECT SLEEP(3)"))
    }

    /// `infoLength` cuts a long statement's text.
    @Test func aCutTextIsTheStatement() {
        #expect(statement("SELECT 1, 2, 3 FROM t").isListed(as: "SELECT 1, 2"))
    }

    /// The server may drop the whitespace and the semicolon around a
    /// statement; neither tells two statements apart.
    @Test func whitespaceAndATrailingSemicolonAreIgnored() {
        #expect(statement("  SELECT 1;\n").isListed(as: "SELECT 1"))
        #expect(statement("SELECT 1").isListed(as: "SELECT 1 ;"))
    }

    @Test func anotherStatementIsNot() {
        #expect(!statement("SELECT SLEEP(3)").isListed(as: "SELECT SLEEP(10)"))
        #expect(!statement("SELECT 1").isListed(as: "SELECT 10"))
    }

    @Test func nothingRunningIsNot() {
        #expect(!statement("SELECT 1").isListed(as: nil))
        #expect(!statement("SELECT 1").isListed(as: ""))
        #expect(!statement("SELECT 1").isListed(as: "  "))
    }

    /// A statement with binds may be listed with its values in place of
    /// the placeholders, so only the text before the first placeholder is
    /// compared.
    @Test func aStatementWithBindsMatchesUpToItsFirstPlaceholder() {
        let read = statement("SELECT * FROM t WHERE id = ? AND name = ?", binds: true)

        #expect(read.isListed(as: "SELECT * FROM t WHERE id = ? AND name = ?"))
        #expect(read.isListed(as: "SELECT * FROM t WHERE id = 42 AND name = 'a'"))
        #expect(read.isListed(as: "SELECT * FROM t WH"))
        #expect(!read.isListed(as: "SELECT * FROM u WHERE id = 42 AND name = 'a'"))
    }
}

/// Holds the statements named in `holding` just before they are sent,
/// until the test releases them, and records every statement that gets
/// that far.
private actor StatementGate {
    private let holding: Set<String>
    private var released: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    private(set) var reached: [String] = []

    init(holding: Set<String>) {
        self.holding = holding
    }

    func arrive(_ sql: String) async {
        reached.append(sql)
        guard holding.contains(sql), !released.contains(sql) else { return }
        await withCheckedContinuation { waiting[sql, default: []].append($0) }
    }

    func release(_ sql: String) {
        released.insert(sql)
        for waiter in waiting.removeValue(forKey: sql) ?? [] { waiter.resume() }
    }

    func releaseAll() {
        for sql in holding { release(sql) }
    }

    /// Polls within `hangLimit`, so a statement that never gets there fails
    /// the test instead of stalling it.
    func waitUntilReached(_ sql: String) async throws {
        let deadline = ContinuousClock.now + hangLimit
        while !reached.contains(sql) {
            guard ContinuousClock.now < deadline else {
                Issue.record("\(sql) never reached the point where it is sent")
                return
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}
