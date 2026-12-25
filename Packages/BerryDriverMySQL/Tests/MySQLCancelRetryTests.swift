import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// Runs without a server. A cancel that reaches the server while it runs
/// nothing for the connection, or while it prepares the statement, ends
/// nothing, and `MySQLStatementStubServer` holds a statement at those points.
/// The driver has to ask again until the statement ends, and must never end
/// another one.
@Suite("MySQL cancel asked until the statement ends")
struct MySQLCancelRetryTests {
    private static let long = "SELECT long_statement"
    private static let short = "SELECT short_statement"

    private func open(_ stub: MySQLStatementStubServer) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "cancel-retry", host: "127.0.0.1", port: stub.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable
        ))
    }

    /// Runs `body` with a connection to a stub server. The stub ends its
    /// statements before the connection closes, however `body` goes.
    private func withConnection(
        refusesPrepare: Bool = false,
        _ body: (MySQLStatementStubServer, MySQLDriverConnection) async throws -> Void
    ) async throws {
        let stub = try await MySQLStatementStubServer(refusesPrepare: refusesPrepare)
        let connection = try await open(stub)
        var failure: Error?
        do { try await body(stub, connection) } catch { failure = error }
        try await stub.stop()
        // Takes the connection's turn, so every statement has ended.
        for try await _ in connection.execute(Self.short) {}
        await connection.close()
        if let failure { throw failure }
    }

    /// How `sql`'s stream ends: nil when it completes.
    private func run(_ stream: AsyncThrowingStream<ResultEvent, Error>) -> Task<DriverError?, Error> {
        Task {
            do {
                for try await _ in stream {}
                return nil
            } catch let error as DriverError {
                return error
            }
        }
    }

    private func expectCancelled(
        _ statement: Task<DriverError?, Error>, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let error = try await within { try await statement.value }
        guard case .cancelled? = error else {
            Issue.record("not cancelled: \(String(describing: error))", sourceLocation: sourceLocation)
            return
        }
    }

    private func expectCompleted(
        _ statement: Task<DriverError?, Error>, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let error = try await within { try await statement.value }
        #expect(error == nil, "\(String(describing: error))", sourceLocation: sourceLocation)
    }

    // MARK: - A cancel that ends nothing

    /// The server has prepared the statement, runs nothing and lists the
    /// connection as idle when the cancel arrives.
    @Test func aCancelBetweenPrepareAndExecuteEndsTheStatement() async throws {
        try await withConnection { stub, connection in
            try await stub.hold(.execute)
            let statement = run(connection.execute(Self.long))
            try await stub.wait { $0.held[.execute] == 1 }

            connection.cancelCurrentQuery()
            try await stub.wait { $0.processListReads >= 1 }
            try await stub.release(.execute)

            try await expectCancelled(statement)
            try await stub.wait { $0.openSessions == 1 }
            let seen = try await stub.observed()
            #expect(seen.killed == 1)
            #expect(seen.logins == 2)
            #expect(connection.cancelsSent == 1)
        }
    }

    /// The server lists the statement while it prepares it, so the KILL goes
    /// out, and the prepare finishes without having noticed it.
    @Test func aKillThePrepareDoesNotNoticeIsSentAgain() async throws {
        try await withConnection { stub, connection in
            try await stub.hold(.prepare)
            let statement = run(connection.execute(Self.long))
            try await stub.wait { $0.held[.prepare] == 1 }

            connection.cancelCurrentQuery()
            try await stub.wait { $0.kills >= 1 }
            try await stub.release(.prepare)

            try await expectCancelled(statement)
            #expect(try await stub.observed().killed == 1)
            #expect(connection.cancelsSent == 1)
        }
    }

    /// Ending the stream ends its consumer at once, so what the server ran
    /// tells whether the cancel got through.
    @Test func aCancelledReadOnlyStreamEndsItsStatement() async throws {
        try await withConnection { stub, connection in
            try await stub.hold(.execute)
            let statement = run(connection.executeReadOnly(Self.long, timeout: .seconds(600)))
            try await stub.wait { $0.held[.execute] == 1 }

            statement.cancel()
            try await stub.wait { $0.processListReads >= 1 }
            try await stub.release(.execute)

            try await stub.wait { $0.killed == 1 }
            try await expectCompleted(run(connection.executeReadOnly(Self.short, timeout: .seconds(600))))
        }
    }

    // MARK: - The text protocol

    /// A statement the server refuses to prepare is sent again as text,
    /// and the same gap is open before it arrives.
    @Test func aCancelBeforeTheTextArrivesEndsTheStatement() async throws {
        try await withConnection(refusesPrepare: true) { stub, connection in
            try await stub.hold(.execute)
            let statement = run(connection.execute(Self.long))
            try await stub.wait { $0.held[.execute] == 1 }

            connection.cancelCurrentQuery()
            try await stub.wait { $0.processListReads >= 1 }
            try await stub.release(.execute)

            try await expectCancelled(statement)
            #expect(try await stub.observed().killed == 1)
        }
    }

    /// A cancel that arrived before the prepare was refused is known by the
    /// time the text would be sent.
    @Test func aStatementCancelledDuringItsPrepareIsNotSentAsText() async throws {
        try await withConnection(refusesPrepare: true) { stub, connection in
            try await stub.hold(.prepare)
            let statement = run(connection.execute(Self.long))
            try await stub.wait { $0.held[.prepare] == 1 }

            connection.cancelCurrentQuery()
            try await stub.wait { $0.kills >= 1 }
            try await stub.release(.prepare)

            try await expectCancelled(statement)
            #expect(try await stub.observed().executed.isEmpty)
            #expect(await connection.textProtocolRetries == 0)
        }
    }

    // MARK: - Before the statement is sent

    @Test func aStatementCancelledBeforeItIsSentIsNotSent() async throws {
        try await withConnection { stub, connection in
            try await stub.hold(.currentDatabase)
            let statement = run(connection.execute(Self.long, in: "berry"))
            try await stub.wait { $0.held[.currentDatabase] == 1 }

            connection.cancelCurrentQuery()
            try await stub.release(.currentDatabase)

            try await expectCancelled(statement)
            #expect(try await stub.observed().prepared.isEmpty)
        }
    }

    /// Names that differ in case make the check of the database ask the
    /// server a second question. A KILL that ends it leaves the check
    /// without an answer, which is not a changed database.
    @Test func aCancelThatEndsTheDatabaseCheckIsACancel() async throws {
        try await withConnection { stub, connection in
            let statement = run(connection.execute(Self.long, in: "BERRY"))
            try await stub.wait { $0.executed == ["SELECT @@lower_case_table_names"] }

            connection.cancelCurrentQuery()

            try await expectCancelled(statement)
            #expect(try await stub.observed().prepared.isEmpty)
        }
    }

    // MARK: - One cancel for a statement

    @Test func manyStopsShareOneSecondConnection() async throws {
        try await withConnection { stub, connection in
            try await stub.hold(.execute)
            let statement = run(connection.execute(Self.long))
            try await stub.wait { $0.held[.execute] == 1 }

            for _ in 0..<5 { connection.cancelCurrentQuery() }
            try await stub.wait { $0.processListReads >= 2 }
            for _ in 0..<5 { connection.cancelCurrentQuery() }
            try await stub.release(.execute)

            try await expectCancelled(statement)
            #expect(connection.cancelsSent == 1)
            #expect(try await stub.observed().logins == 2)
        }
    }

    /// The statement ends by itself before any KILL, and the cancel sent for
    /// it must not go on to end the next one.
    @Test func theNextStatementGetsNoKill() async throws {
        try await withConnection { stub, connection in
            try await stub.hold(.execute)
            let first = run(connection.execute(Self.short))
            try await stub.wait { $0.held[.execute] == 1 }
            connection.cancelCurrentQuery()
            try await stub.wait { $0.processListReads >= 1 }
            try await stub.release(.execute)
            try await expectCompleted(first)

            let next = run(connection.execute(Self.long))
            try await stub.wait { $0.executed.contains(Self.long) }
            // The second connection closes once its cancel is over.
            try await stub.wait { $0.openSessions == 1 }
            #expect(try await stub.observed().kills == 0)
            try await stub.endStatements()
            try await expectCompleted(next)
        }
    }

    /// The statement ends while a KILL for it is on its way. The next one is
    /// sent only once the server has answered that KILL.
    @Test func aKillOnItsWayHoldsTheNextStatementBack() async throws {
        try await withConnection { stub, connection in
            try await stub.hold(.kill)
            let first = run(connection.execute(Self.long))
            try await stub.wait { $0.executed == [Self.long] }
            connection.cancelCurrentQuery()
            try await stub.wait { $0.held[.kill] == 1 }

            try await stub.endStatements()
            let next = run(connection.execute(Self.short))
            // Long enough for a statement that does not wait to arrive. A
            // pass does not depend on it.
            try await Task.sleep(nanoseconds: 200_000_000)
            #expect(try await stub.observed().prepared == [Self.long])
            try await stub.release(.kill)

            try await expectCompleted(first)
            try await expectCompleted(next)
            #expect(try await stub.observed().killed == 0)
        }
    }

    // MARK: - The end of a cancel

    /// Disconnecting stops the running statement and closes the connection
    /// at once. The server would run the statement on. It is sent as text,
    /// so that no prepared statement is open if the connection closes too
    /// early (`MySQLStatementStubServer.stop()`).
    @Test func aCloseLetsTheCancelEndItsStatementFirst() async throws {
        let stub = try await MySQLStatementStubServer(refusesPrepare: true)
        let connection = try await open(stub)
        let statement = run(connection.execute(Self.long))
        try await stub.wait { $0.executed == [Self.long] }
        let queued = run(connection.execute(Self.short))
        connection.cancelCurrentQuery()

        await connection.close()

        #expect(try await stub.observed().killed == 1)
        try await expectCancelled(statement)
        _ = try await within { try await queued.value }
        // A statement that waited for its turn does not start on the way.
        #expect(try await stub.observed().executed == [Self.long])
        try await stub.stop()
    }

    /// The statement does not end, so the close goes on without it.
    @Test func closingTheConnectionEndsItsCancel() async throws {
        let stub = try await MySQLStatementStubServer()
        let connection = try await open(stub)
        // Held in the prepare, so no prepared statement is open when the
        // connection closes (`MySQLStatementStubServer.stop()`).
        try await stub.hold(.prepare)
        let statement = run(connection.execute(Self.long))
        try await stub.wait { $0.held[.prepare] == 1 }
        connection.cancelCurrentQuery()
        try await stub.wait { $0.kills >= 1 }

        await connection.close()

        try await stub.wait { $0.openSessions == 0 }
        _ = try await within { try await statement.value }
        try await stub.stop()
    }

    /// A statement no KILL ends does not keep the second connection for
    /// good, and Stop works again after that.
    @Test func aCancelGivesUpAfterItsLimitAndCanBeAskedForAgain() async throws {
        try await withConnection { stub, connection in
            connection.limitCancelsForTesting(to: .milliseconds(300))
            try await stub.hold(.prepare)
            let statement = run(connection.execute(Self.long))
            try await stub.wait { $0.held[.prepare] == 1 }
            connection.cancelCurrentQuery()
            try await stub.wait { $0.logins == 2 && $0.openSessions == 1 }

            connection.limitCancelsForTesting(to: hangLimit)
            connection.cancelCurrentQuery()
            try await stub.wait { $0.logins == 3 && $0.kills >= 1 }
            try await stub.release(.prepare)

            try await expectCancelled(statement)
            #expect(connection.cancelsSent == 2)
        }
    }

    /// A server at its connection limit refuses the cancel's login until
    /// another session ends. One Stop is enough: the cancel makes its
    /// connection again while the statement runs.
    @Test func aRefusedSecondConnectionIsMadeAgain() async throws {
        try await withConnection { stub, connection in
            let statement = run(connection.execute(Self.long))
            try await stub.wait { $0.executed == [Self.long] }
            try await stub.refuseLogins(2)
            connection.cancelCurrentQuery()

            try await expectCancelled(statement)
            let seen = try await stub.observed()
            #expect(seen.logins == 4)
            #expect(seen.killed == 1)
            #expect(connection.cancelsSent == 1)
        }
    }

    /// Error 1045, a refused login, fails the same way each time, and each
    /// try counts against an account with FAILED_LOGIN_ATTEMPTS
    /// (https://dev.mysql.com/doc/refman/8.4/en/password-management.html#failed-login-tracking).
    /// The cancel ends there, and the next Stop makes one login of its own.
    @Test func aRefusedLoginIsNotMadeAgain() async throws {
        try await withConnection { stub, connection in
            let statement = run(connection.execute(Self.long))
            try await stub.wait { $0.executed == [Self.long] }
            try await stub.refuseLogins(1, code: 1045)
            connection.cancelCurrentQuery()
            try await stub.wait { $0.logins == 2 }

            // Until the refusal has reached the driver, a Stop belongs to
            // the first cancel.
            while try await stub.observed().killed == 0, connection.cancelsSent < 2 {
                connection.cancelCurrentQuery()
                try await Task.sleep(nanoseconds: 5_000_000)
            }

            try await expectCancelled(statement)
            #expect(connection.cancelsSent == 2)
            #expect(try await stub.observed().logins == 3)
        }
    }

    /// A close waits for a cancel to end its statement, but not for one that
    /// has no connection to send the KILL on.
    @Test func aCloseDoesNotWaitForACancelWhoseConnectionWasRefused() async throws {
        let box = MySQLCancelBox(config: ConnectionConfig(driver: .mysql, name: "box", host: "127.0.0.1", port: 1))
        let turn = StatementTurn()
        box.connectionID = 7
        box.started(by: turn)
        #expect(box.startCancel() != nil)

        box.cancelConnection(refused: true)
        try await within(.seconds(30)) { await box.cancelSettled(within: .seconds(600)) }

        box.cancelConnection(refused: false)
        let started = ContinuousClock.now
        await box.cancelSettled(within: .milliseconds(300))
        #expect(ContinuousClock.now - started >= .milliseconds(300))
        withExtendedLifetime(turn) {}
    }

    /// A cancel whose connection is refused until its limit ends there, and
    /// Stop works again after that.
    @Test func aSecondConnectionRefusedUntilTheLimitLeavesTheNextStopFree() async throws {
        try await withConnection { stub, connection in
            connection.limitCancelsForTesting(to: .milliseconds(300))
            let statement = run(connection.execute(Self.long))
            try await stub.wait { $0.executed == [Self.long] }
            try await stub.refuseLogins(1)
            connection.cancelCurrentQuery()
            try await stub.wait { $0.logins == 2 }
            connection.limitCancelsForTesting(to: hangLimit)

            // The first cancel ends a moment after its limit, and until
            // then a Stop belongs to it.
            let deadline = ContinuousClock.now + hangLimit
            while connection.cancelsSent < 2, ContinuousClock.now < deadline {
                connection.cancelCurrentQuery()
                try await Task.sleep(nanoseconds: 5_000_000)
            }

            try await expectCancelled(statement)
            #expect(connection.cancelsSent == 2)
        }
    }
}
