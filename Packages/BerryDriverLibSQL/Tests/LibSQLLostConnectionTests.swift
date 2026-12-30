import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverLibSQL

@Suite("libSQL requests on a connection the server closes")
struct LibSQLLostConnectionTests {
    private static let done = #"{"type":"ok","response":{"type":"execute","result":{"cols":[],"rows":[],"affected_row_count":0}}}"#
    private static let closed = #"{"baton":null,"results":[\#(done),{"type":"ok","response":{"type":"close"}}]}"#
    private static let open =
        #"{"baton":"b1","results":[\#(done),{"type":"ok","response":{"type":"get_autocommit","is_autocommit":false}}]}"#

    /// Answers until a request holds `lost`, then drops the connection for it
    /// unless it comes on a new one.
    private func server(losing lost: String) throws -> LoopbackHTTPStub {
        try LoopbackHTTPStub { request in
            let body = String(decoding: request.body, as: UTF8.self)
            if body.contains(lost), request.turn > 1 { return .close }
            return .answer(body.contains("BEGIN") || body.contains("SAVEPOINT") ? Self.open : Self.closed)
        }
    }

    private func connection(to server: LoopbackHTTPStub) async throws -> LibSQLConnection {
        try await within { try await LibSQLDriver.connect(.libsql(host: "http://127.0.0.1:\(server.port)")) }
    }

    private func run(_ sql: String, on connection: LibSQLConnection) async throws {
        try await within { for try await _ in connection.execute(sql) {} }
    }

    private func requests(_ sql: String, _ server: LoopbackHTTPStub) -> [LoopbackHTTPStub.Request] {
        server.requests.filter { String(decoding: $0.body, as: UTF8.self).contains(sql) }
    }

    /// A BEGIN alone saves nothing, and the first edit after a pause starts
    /// with one.
    @Test("What saves nothing is sent once more, on a new connection", arguments: ["SELECT 2", "BEGIN"])
    func readIsSentOnceMore(sql: String) async throws {
        let server = try server(losing: sql)
        defer { server.stop() }
        let connection = try await connection(to: server)

        try await run(sql, on: connection)

        let sent = requests(sql, server)
        #expect(sent.count == 2)
        #expect(sent.last?.turn == 1)
    }

    @Test("A statement with a null character is not sent")
    func nullCharacterIsRefused() async throws {
        let server = try server(losing: "never")
        defer { server.stop() }
        let connection = try await connection(to: server)
        await #expect(throws: DriverError.self) { try await run("DELETE FROM berry\u{0} WHERE id = 1", on: connection) }
        #expect(requests("berry", server).isEmpty)
    }

    @Test("Stop ends the second request")
    func stopDuringTheSecondRequest() async throws {
        let server = try LoopbackHTTPStub { request in
            guard String(decoding: request.body, as: UTF8.self).contains("SELECT 2") else { return .answer(Self.closed) }
            return request.turn == 1 ? .hold : .close
        }
        defer { server.stop() }
        let connection = try await connection(to: server)

        let read = Task { try await run("SELECT 2", on: connection) }
        try await within { while requests("SELECT 2", server).count < 2 { try await Task.sleep(nanoseconds: 10_000_000) } }
        connection.cancelCurrentQuery()

        do {
            try await read.value
            Issue.record("expected the read to be cancelled")
        } catch DriverError.cancelled {}
        #expect(requests("SELECT 2", server).count == 2)
    }

    @Test("The sidebar's reads are sent once more")
    func introspectionIsSentOnceMore() async throws {
        let server = try server(losing: "SELECT 3")
        defer { server.stop() }
        let connection = try await connection(to: server)

        _ = try await within { try await connection.queryAll("SELECT 3") }

        #expect(requests("SELECT 3", server).count == 2)
    }

    @Test("A write is sent once and says that its outcome is unknown", arguments: [
        "INSERT INTO t VALUES (1)", "SELECT 1; DELETE FROM t",
    ])
    func writeIsSentOnce(sql: String) async throws {
        let word = sql.contains("INSERT") ? "INSERT" : "DELETE"
        let server = try server(losing: word)
        defer { server.stop() }
        let connection = try await connection(to: server)

        do {
            try await run(sql, on: connection)
            Issue.record("expected an error")
        } catch DriverError.connectionLost(let detail) {
            #expect(detail.contains("not known whether"))
        }
        #expect(requests(word, server).count == 1)
    }

    /// The server may have saved before the connection went, so the error
    /// must not say that the transaction was rolled back. RELEASE saves when
    /// its savepoint opened the transaction
    /// (https://www.sqlite.org/lang_savepoint.html), and a statement after a
    /// ROLLBACK is saved on its own. Where a transaction would be open now,
    /// what follows is refused until a ROLLBACK.
    @Test("The end of a transaction without an answer says that its outcome is unknown", arguments: [
        ("BEGIN", "COMMIT", ServerTransactionState.none),
        ("BEGIN", "COMMIT; BEGIN", .open),
        ("BEGIN", "ROLLBACK; INSERT INTO t VALUES (1)", .none),
        ("SAVEPOINT s", "RELEASE s", .open),
    ])
    func endWithoutAnswer(start: String, end: String, state: ServerTransactionState) async throws {
        let word = String(end.prefix { $0.isLetter })
        let server = try server(losing: word)
        defer { server.stop() }
        let connection = try await connection(to: server)
        try await run(start, on: connection)

        await expectUnknownOutcome { try await run(end, on: connection) }

        #expect(requests(word, server).count == 1)
        #expect(await connection.serverTransactionState() == state)
    }

    @Test("Stop during a COMMIT does not say that the transaction was rolled back")
    func stopDuringCommit() async throws {
        let server = try LoopbackHTTPStub { request in
            let body = String(decoding: request.body, as: UTF8.self)
            return body.contains("COMMIT") ? .hold : .answer(body.contains("BEGIN") ? Self.open : Self.closed)
        }
        defer { server.stop() }
        let connection = try await connection(to: server)
        try await run("BEGIN", on: connection)

        let commit = Task { try await run("COMMIT", on: connection) }
        try await within { while requests("COMMIT", server).isEmpty { try await Task.sleep(nanoseconds: 10_000_000) } }
        connection.cancelCurrentQuery()

        await expectUnknownOutcome { try await commit.value }
        #expect(await connection.serverTransactionState() == .none)
    }

    /// The connection still works, so it is the statement that took too long.
    @Test("A read without an answer in time counts as stopped, and a write as unknown")
    func requestWithoutAnAnswerInTime() async throws {
        let server = try LoopbackHTTPStub { request in
            let body = String(decoding: request.body, as: UTF8.self)
            return body.contains("SELECT 4") || body.contains("INSERT") ? .hold : .answer(Self.closed)
        }
        defer { server.stop() }
        let connection = try await within {
            try await LibSQLDriver.connect(.libsql(host: "http://127.0.0.1:\(server.port)"), timeoutSeconds: 1)
        }

        let reads: [() async throws -> Void] = [
            { try await run("SELECT 4", on: connection) }, { _ = try await connection.queryAll("SELECT 4") },
        ]
        for read in reads {
            do {
                try await read()
                Issue.record("expected an error")
            } catch {
                #expect((error as? DriverError)?.isStopByServer == true, "\(error)")
            }
        }
        await expectUnknownOutcome { try await run("INSERT INTO t VALUES (1)", on: connection) }
        #expect(requests("INSERT", server).count == 1)
        try await run("SELECT 5", on: connection)
    }

    @Test("A server that does not answer at all is a failed connection")
    func connectionWithoutAnAnswer() async throws {
        let server = try LoopbackHTTPStub { _ in .hold }
        defer { server.stop() }
        do {
            _ = try await within {
                try await LibSQLDriver.connect(.libsql(host: "http://127.0.0.1:\(server.port)"), timeoutSeconds: 1)
            }
            Issue.record("expected an error")
        } catch DriverError.connectionFailed {}
    }

    @Test("A read that is stopped takes the open transaction with it")
    func stopLosesTheTransaction() async throws {
        let server = try LoopbackHTTPStub { request in
            let body = String(decoding: request.body, as: UTF8.self)
            return body.contains("COUNT") ? .hold : .answer(body.contains("BEGIN") ? Self.open : Self.closed)
        }
        defer { server.stop() }
        let connection = try await connection(to: server)
        #expect(await !connection.losesTransactionOnStop())
        try await run("BEGIN", on: connection)
        #expect(await connection.losesTransactionOnStop())

        let count = Task { try await run("SELECT COUNT(*) FROM t", on: connection) }
        try await within { while requests("COUNT", server).isEmpty { try await Task.sleep(nanoseconds: 10_000_000) } }
        connection.cancelCurrentQuery()

        do {
            try await count.value
            Issue.record("expected an error")
        } catch DriverError.queryFailed(let message, _, _) {
            #expect(message.contains("rolled back"))
        }
        // Nothing is left to lose, though a ROLLBACK is still asked for.
        #expect(await !connection.losesTransactionOnStop())
        #expect(await connection.serverTransactionState() == .open)
    }

    private func expectUnknownOutcome(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected an error")
        } catch {
            #expect((error as? DriverError)?.isWriteOutcomeUnknown == true, "\(error)")
        }
    }

    @Test("A statement of an open transaction is not sent again")
    func statementInATransaction() async throws {
        let server = try server(losing: "SELECT 2")
        defer { server.stop() }
        let connection = try await connection(to: server)
        try await run("BEGIN", on: connection)

        do {
            try await run("SELECT 2", on: connection)
            Issue.record("expected an error")
        } catch DriverError.connectionFailed(let detail) {
            #expect(detail.contains("rolled back"))
        }
        #expect(requests("SELECT 2", server).count == 1)
    }
}
