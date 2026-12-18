import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@Suite("Recorded connection")
struct RecordedConnectionTests {
    /// Drains `stream`, returning its rows, so each statement has finished
    /// before the next one starts and the recorded order is the call order.
    private func rows(of stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in stream {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    /// An exact script answers a statement that differs only in whitespace,
    /// and refuses one it does not hold, even when the text contains a
    /// scripted one, so a test notices a statement it did not expect.
    @Test func exactModeRejectsUnscriptedStatement() async throws {
        let connection = RecordedConnection(replies: [
            .rows("SELECT 1", columns: ["one"], rows: [[.int(1)]]),
        ])

        #expect(try await rows(of: connection.execute("  SELECT\n  1 ")) == [[.int(1)]])
        await #expect(throws: RecordedConnection.Failure.unexpectedStatement("SELECT 1 FROM t")) {
            _ = try await rows(of: connection.execute("SELECT 1 FROM t"))
        }
        #expect(connection.statements == ["  SELECT\n  1 ", "SELECT 1 FROM t"])
    }

    /// In the contains mode the first reply whose text the statement contains
    /// answers it, and a statement no reply matches completes without rows,
    /// so a test scripts only the statements it asserts on.
    @Test func containsModeAnswersByTheFirstMatchingReply() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("pg_stat_user_indexes"),
            .rows("pg_stat_user", columns: ["n"], rows: [[.int(7)]]),
        ])

        #expect(try await rows(of: connection.execute("SELECT n FROM pg_stat_user_tables")) == [[.int(7)]])
        await #expect(throws: DriverError.self) {
            _ = try await rows(of: connection.execute("SELECT n FROM pg_stat_user_indexes"))
        }
        #expect(try await rows(of: connection.execute("SELECT version()")).isEmpty)
    }

    /// Connections that share a log keep their own order, and the log keeps
    /// the order across them, so a test can say which connection a statement
    /// went to and that it did not go to another.
    @Test func recordsStatementOrderPerConnection() async throws {
        let log = RecordedConnection.Log()
        let main = RecordedConnection(matching: .contains, log: log)
        let probe = RecordedConnection(matching: .contains, log: log)

        _ = try await rows(of: main.execute("SELECT 'main 1'"))
        _ = try await rows(of: probe.execute("SELECT 'probe 1'"))
        _ = try await rows(of: main.execute("SELECT 'main 2'"))

        #expect(main.statements == ["SELECT 'main 1'", "SELECT 'main 2'"])
        #expect(probe.statements == ["SELECT 'probe 1'"])
        #expect(log.calls(on: probe.id).map(\.sql) == ["SELECT 'probe 1'"])
        #expect(log.calls.map(\.connection) == [main.id, probe.id, main.id])
    }

    @Test func recordsEntryPointForReadOnlyExecuting() async throws {
        let connection = RecordedConnection(replies: [
            .rows("SELECT * FROM t WHERE a = $1 AND b = $2", columns: ["a"], rows: [[.int(1)]]),
            .completes("SELECT 2"),
        ])

        try await connection.prepareReadOnly()
        _ = try await rows(of: connection.executeReadOnly(
            "SELECT * FROM t WHERE a = $1 AND b = $2", parameters: [.int(1), .text("x")], timeout: .seconds(5)
        ))
        _ = try await rows(of: connection.executeReadOnly("SELECT 2", timeout: .seconds(3)))

        #expect(connection.calls.map(\.entryPoint) == [.prepareReadOnly, .executeReadOnly, .executeReadOnly])
        #expect(connection.calls.map(\.sql) == [nil, "SELECT * FROM t WHERE a = $1 AND b = $2", "SELECT 2"])
        #expect(connection.calls.map(\.timeout) == [nil, .seconds(5), .seconds(3)])
        #expect(connection.calls.map(\.parameterCount) == [0, 2, 0])
    }

    /// A failure scripted for the read-only setup is thrown from
    /// `prepareReadOnly`, as a driver whose server refuses the mode does.
    @Test func prepareReadOnlyThrowsTheScriptedSetupFailure() async throws {
        let connection = RecordedConnection(readOnlySetup: DriverError.readOnlyUnavailable("refused"))

        await #expect(throws: DriverError.self) { try await connection.prepareReadOnly() }
        #expect(connection.calls.map(\.entryPoint) == [.prepareReadOnly])
    }

    /// `execute` records the catalog read scope its statement ran in and the
    /// bound `boundEachStatement` set, which is all a caller of that entry
    /// point can tell apart.
    @Test func recordsTheScopeAndBoundOfAnExecutedStatement() async throws {
        let connection = RecordedConnection(matching: .contains, scopesReads: true, boundsStatements: true)

        _ = try await rows(of: connection.execute("SELECT 'before'"))
        #expect(await connection.boundEachStatement(by: .seconds(30)))
        let scope = try await connection.withCatalogReads {
            _ = try await rows(of: connection.execute("SELECT 'inside'"))
            return CatalogReadScope.current
        }

        #expect(connection.calls.map(\.entryPoint) == [.execute, .execute])
        #expect(connection.calls.map(\.timeout) == [nil, .seconds(30)])
        #expect(connection.calls.map(\.scope) == [nil, scope])
        #expect(connection.openedScopes == [scope].compactMap { $0 })
        #expect(connection.endedScopes == [RecordedConnection.EndedScope(scope: scope!, commit: true)])
    }

    /// Without the scripted capability a connection reports what a server
    /// without it does: no scope to open, no per-statement bound.
    @Test func capabilitiesAreOffUnlessScripted() async throws {
        let connection = RecordedConnection()

        #expect(try await connection.beginCatalogReads() == nil)
        #expect(await connection.boundEachStatement(by: .seconds(30)) == false)
        #expect(connection.statementBound == nil)
    }

    /// `hold` runs after the statement is recorded and before it is
    /// answered, so a test can see a statement that is still running.
    @Test func holdKeepsAStatementRunningAfterItIsRecorded() async throws {
        let entered = AsyncStream<String>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let connection = RecordedConnection(matching: .contains, hold: { sql in
            entered.continuation.yield(sql)
            for await _ in release.stream { return }
        })

        let running = Task { try await rows(of: connection.execute("SELECT 'held'")) }
        let held = try await within { () -> String? in
            for await sql in entered.stream { return sql }
            return nil
        }
        #expect(held == "SELECT 'held'")
        #expect(connection.statements == ["SELECT 'held'"])
        release.continuation.yield()
        _ = try await running.value
    }
}
