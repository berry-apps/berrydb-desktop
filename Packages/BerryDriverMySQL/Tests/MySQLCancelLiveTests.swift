import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// A cancel that reaches a real server at the points where one KILL is not
/// enough, on every server of `TestServer.mysqlFamily`; skipped when none is
/// set. `MySQLCancelRetryTests` checks the driver's side of each without a
/// server.
@Suite("MySQL cancel between prepare and execute", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLCancelLiveTests {
    enum Path: CaseIterable {
        case plain, readOnly
    }

    /// Runs for hours; the cancel conformance test relies on the same join.
    private static func heavyQuery(_ marker: String) -> String {
        """
        SELECT count(*), '\(marker)'
        FROM information_schema.columns a,
             information_schema.columns b,
             information_schema.columns c
        """
    }

    private static func marker() -> String {
        "berry-cancel-probe-" + UUID().uuidString.prefix(8).lowercased()
    }

    private func open(_ server: TestServer, port: Int? = nil) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "cancel-live", host: port == nil ? server.host : "127.0.0.1",
            port: port ?? server.port, username: server.username, password: server.password,
            database: server.database, tlsMode: port == nil ? .prefer : .disable
        ))
    }

    /// What the process list says of a session.
    private struct Listed {
        let id: String
        let command: String
        let state: String
    }

    /// The other sessions whose statement holds `marker`.
    private func sessions(marked marker: String, on watcher: MySQLDriverConnection) async throws -> [Listed] {
        try await watcher.queryAll(
            "SELECT ID, COMMAND, STATE FROM information_schema.PROCESSLIST "
                + "WHERE ID <> CONNECTION_ID() AND INFO LIKE '%\(marker)%'"
        ).map { row in
            let texts = row.map { $0.displayString ?? "" }
            return Listed(id: texts[0], command: texts[1], state: texts[2])
        }
    }

    private func wait(_ what: Comment, until condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record(what)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func drain(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws {
        for try await _ in stream {}
    }

    /// Ends what is left of a failed test's statement, so it does not run on
    /// for hours. The connection's own cancel is what the tests check.
    private func endStatements(marked marker: String, on watcher: MySQLDriverConnection) async {
        for session in (try? await sessions(marked: marker, on: watcher)) ?? [] {
            _ = try? await watcher.queryAll("KILL QUERY \(session.id)")
        }
    }

    /// The relay stops the COM_STMT_EXECUTE until the server has answered
    /// the cancel's first look at the process list, where the connection
    /// reads as idle, so that look cannot end the statement.
    @Test(arguments: TestServer.mysqlFamily, Path.allCases)
    func aCancelBetweenPrepareAndExecuteEndsTheStatement(server: TestServer, path: Path) async throws {
        let relay = try MySQLExecuteRelay(host: server.host, port: server.port)
        let port = try await relay.start()
        defer { relay.stop() }
        let connection = try await open(server, port: port)
        let watcher = try await open(server)
        let marker = Self.marker()

        let sql = Self.heavyQuery(marker)
        let statement = Task {
            switch path {
            case .plain: try await drain(connection.execute(sql))
            case .readOnly: try await drain(connection.executeReadOnly(sql, timeout: .seconds(600)))
            }
        }
        try await wait("the statement was never prepared") { relay.isHolding }
        connection.cancelCurrentQuery()
        try await wait("the cancel never read the process list") { relay.processListAnswers >= 1 }
        relay.release()

        let error = await #expect(throws: DriverError.self) {
            try await within { try await statement.value }
        }
        if case .cancelled? = error {} else { Issue.record("not cancelled: \(String(describing: error))") }
        let cancels = connection.cancelsSent
        await endStatements(marked: marker, on: watcher)
        _ = await statement.result
        await connection.close()
        await watcher.close()

        #expect(cancels == 1)
    }

    /// A statement's text is in the process list while the server prepares
    /// it, as it is while the statement runs, and only the command tells the
    /// two apart. A test that waits for the text alone can send its KILL
    /// during the prepare. The prepare is held by a DROP TABLE that waits
    /// for an open transaction: a prepare needs a shared metadata lock on
    /// each table and waits behind the exclusive one asked for before it
    /// (https://dev.mysql.com/doc/refman/8.4/en/metadata-locking.html). A
    /// prepare that waits there does notice a KILL.
    @Test(arguments: TestServer.mysqlFamily)
    func theProcessListShowsAStatementBeingPrepared(server: TestServer) async throws {
        let connection = try await open(server)
        let watcher = try await open(server)
        let reader = try await open(server)
        let dropper = try await open(server)
        let marker = Self.marker()
        let table = "berry_cancel_" + UUID().uuidString.prefix(8).lowercased()
        _ = try await reader.queryAll("CREATE TABLE \(table) (id INT PRIMARY KEY)")
        _ = try await reader.queryAll("START TRANSACTION")
        _ = try await reader.queryAll("SELECT * FROM \(table)")
        let drop = Task { try await dropper.queryAll("DROP TABLE \(table)") }
        try await wait("the DROP TABLE never waited for the transaction") {
            try await sessions(marked: "DROP TABLE \(table)", on: watcher).contains { $0.state.contains("metadata lock") }
        }

        let statement = Task { try await drain(connection.execute("SELECT id, '\(marker)' FROM \(table)")) }
        try await wait("the prepare never waited for the DROP TABLE") {
            try await sessions(marked: marker, on: watcher).contains { $0.state.contains("metadata lock") }
        }
        let listed = try await sessions(marked: marker, on: watcher)
        connection.cancelCurrentQuery()
        let error = await #expect(throws: DriverError.self) {
            try await within { try await statement.value }
        }

        _ = try await reader.queryAll("COMMIT")
        _ = try await drop.value
        _ = await statement.result
        for opened in [connection, watcher, reader, dropper] { await opened.close() }
        #expect(listed.map(\.command) == ["Prepare"])
        if case .cancelled? = error {} else { Issue.record("not cancelled: \(String(describing: error))") }
    }
}
