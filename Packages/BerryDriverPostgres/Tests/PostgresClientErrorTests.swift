import BerryDriverKit
import BerryDriverTestKit
import Foundation
import PostgresNIO
import Testing

@testable import BerryDriverPostgres

/// A `PSQLError` without server information comes from PostgresNIO itself,
/// and only its code is mapped.
@Suite("Postgres client error codes")
struct PostgresClientErrorTests {
    @Test func aConnectionThatIsGoneIsALostConnection() {
        for code in [PSQLError.Code.serverClosedConnection, .clientClosedConnection, .connectionError, .uncleanShutdown] {
            guard case .connectionLost(let detail) = PostgresDriverConnection.clientError(code) else {
                Issue.record("\(code): \(PostgresDriverConnection.clientError(code))")
                continue
            }
            #expect(detail == "PostgreSQL client error: \(code)")
        }
    }

    /// PostgresNIO raises `queryCancelled` when the reader of a statement's
    /// rows goes away and keeps the connection open
    /// (`ConnectionStateMachine.shouldCloseConnection`, PostgresNIO 1.33.0).
    @Test func aCancelPostgresNIOMadeIsACancel() {
        #expect({ if case .cancelled = PostgresDriverConnection.clientError(.queryCancelled) { true } else { false } }())
    }

    @Test func anyOtherCodeIsAFailedStatementThatNamesTheCode() {
        for code in [PSQLError.Code.tooManyParameters, .messageDecodingFailure, .unexpectedBackendMessage, .invalidCommandTag] {
            guard case .queryFailed(let message, nil, _) = PostgresDriverConnection.clientError(code) else {
                Issue.record("\(code): \(PostgresDriverConnection.clientError(code))")
                continue
            }
            #expect(message == "PostgreSQL client error: \(code)")
        }
    }
}

@Suite("Postgres server errors")
struct PostgresServerErrorTests {
    private func error(_ values: [PSQLError.ServerInfo.Field: String]) -> DriverError {
        PostgresDriverConnection.serverError { values[$0] }
    }

    @Test func everyPartOfTheErrorIsKept() {
        let mapped = error([
            .message: "m", .sqlState: "23505", .detail: "d", .hint: "h", .locationContext: "w", .internalQuery: "q",
            .schemaName: "s", .tableName: "t", .columnName: "c", .constraintName: "n", .dataTypeName: "y", .position: "15",
        ])
        guard case .queryFailed("m", nil, let fields?) = mapped else {
            Issue.record("\(mapped)")
            return
        }
        #expect([
            fields.code, fields.detail, fields.hint, fields.context, fields.internalQuery, fields.schema, fields.table,
            fields.column, fields.constraint, fields.dataType,
        ] == ["23505", "d", "h", "w", "q", "s", "t", "c", "n", "y"])
        #expect(fields.place == .scalar(15))
    }

    @Test func anErrorWithoutAMessageNamesItsCode() {
        guard case .queryFailed("PostgreSQL server error XX000", nil, _?) = error([.sqlState: "XX000"]),
              case .cancelled = error([.sqlState: "57014"]) else {
            Issue.record("mapped otherwise")
            return
        }
    }

    /// The server's `statement_timeout` and a cancel from another session
    /// come with the SQLSTATE of a cancel.
    @Test func aStopNobodyAskedForHereIsAFailure() {
        let reason = "canceling statement due to statement timeout"
        let mapped = PostgresDriverConnection.serverError(isOwnStop: false) { [.sqlState: "57014", .message: reason][$0] }
        guard case .queryFailed(reason, nil, let fields?) = mapped else {
            Issue.record("\(mapped)")
            return
        }
        #expect(fields.code == "57014")
        #expect(mapped.isStopByServer)
        #expect(error([.sqlState: "55P03"]).isStopByServer)
    }

    /// The code is also that of a function that does not exist.
    @Test(arguments: [("getTypeBinaryOutputInfo", true), ("array_send", true), ("get_range_io_data", true), ("ParseFuncOrColumn", false)])
    func aTypeWithoutABinaryFormIsToldFromAMissingFunction(routine: String, needsTextCast: Bool) {
        guard case .queryFailed(_, nil, let fields?) = error([.sqlState: "42883", .routine: routine, .message: "m"]) else {
            Issue.record("mapped otherwise")
            return
        }
        #expect(fields.needsTextCast == needsTextCast)
    }

    /// Terminated by an administrator, and a shutdown. Another error of a
    /// statement leaves the session open.
    @Test(arguments: [("57P01", "FATAL", true), ("57P02", "PANIC", true), ("42P01", "ERROR", false)])
    func theServerEndsTheSessionAfterAFatalError(code: String, severity: String, isLost: Bool) {
        let mapped = error([.sqlState: code, .severity: severity, .message: "m"])
        let detail: String? = if case .connectionLost(let detail) = mapped { detail } else { nil }
        #expect(detail == (isLost ? "m" : nil))
    }

    private func makeBox(pid: Int32? = 7) -> PostgresCancelBox {
        let box = PostgresCancelBox(config: ConnectionConfig(driver: .postgres, name: "cancel-box"))
        box.backendPID = pid
        return box
    }

    @Test func aCancelIsSentOnceForTheStatementsThatRunThen() async throws {
        #expect(makeBox().startCancel() == nil)
        let unknown = makeBox(pid: nil)
        _ = await unknown.started("SELECT 0")
        #expect(unknown.startCancel() == nil)

        let box = makeBox()
        let stopped = await box.started("SELECT 1")
        let target = try #require(box.startCancel())
        #expect(target.pid == 7 && target.statements == [stopped])
        #expect(box.startCancel() == nil)
        // Given up, as when no second connection opens.
        box.cancelFinished(for: target.statements)
        #expect(box.startCancel()?.statements == [stopped])
        #expect(await box.ended(stopped))
        #expect(box.sendCancel(for: target.statements) == nil)
        let next = await box.started("SELECT 1")
        #expect(await !box.ended(next))
    }

    /// The other one is another stream's.
    @Test func aStopNamesItsStatement() async throws {
        let box = makeBox()
        let other = await box.started("SELECT 1"), stopped = await box.started("SELECT 1")
        #expect(box.startCancel(of: UUID()) == nil)
        #expect(box.startCancel(of: stopped)?.statements == [stopped])
        #expect(await !box.ended(other))
        box.cancelFinished(for: [stopped])
        #expect(await box.ended(stopped))
    }

    /// Two runs of one text, the first of them stopped.
    @Test func theNextStatementWaitsForTheCancelOfTheLastOne() async throws {
        let box = makeBox(), order = Order()
        let first = await box.started("SELECT 1")
        let target = try #require(box.startCancel())
        let second = Task {
            let id = await box.started("SELECT 1")
            order.add("second started")
            return id
        }
        let cancel = try #require(box.sendCancel(for: target.statements))
        #expect(cancel.texts == ["SELECT 1"])
        let end = Task {
            _ = await box.ended(first)
            order.add("first ended")
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(order.steps.isEmpty)
        order.add("answered")
        box.cancelAnswered(cancel.id)
        await end.value
        let id = await second.value
        #expect(order.steps.first == "answered" && order.steps.count == 3)
        #expect(await !box.ended(id))
    }

    private final class Order: @unchecked Sendable {
        private let lock = NSLock()
        private var _steps: [String] = []
        var steps: [String] { lock.withLock { _steps } }
        func add(_ step: String) { lock.withLock { _steps.append(step) } }
    }
}

/// Runs against a real PostgreSQL from `BERRYDB_TEST_POSTGRES`; skipped when
/// the variable is unset.
@Suite("Postgres client-side errors", .serialized, .enabled(if: TestServer.postgres != nil))
struct PostgresClientErrorLiveTests {
    private static let probe = "berry-client-error-probe"

    private func config(port: Int? = nil) -> ConnectionConfig {
        let server = TestServer.postgres!
        return ConnectionConfig(
            driver: .postgres, name: "client-error", host: port == nil ? server.host : "127.0.0.1",
            port: port ?? server.port, username: server.username, password: server.password,
            database: server.database
        )
    }

    @discardableResult
    private func drain(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in stream {
            if case let .rows(batch) = event { rows += batch }
        }
        return rows
    }

    /// What PostgresNIO 1.33.0's `PSQLError.debugDescription` carries
    /// besides the code: the query, the file and line of the call, and the
    /// underlying error.
    private func debugText(in text: String) -> [String] {
        ["PSQLError", "PostgresQuery", Self.probe, "triggeredFromRequestInFile", "line:", ".swift", "underlying"]
            .filter { text.contains($0) }
    }

    /// Waits, at most 30 s, until the server runs `statement`.
    private func waitUntilRunning(_ statement: String, on watcher: PostgresDriverConnection) async throws {
        let quoted = "'" + statement.replacingOccurrences(of: "'", with: "''") + "'"
        let deadline = ContinuousClock.now + .seconds(30)
        while try await drain(watcher.execute(
            "SELECT count(*) FROM pg_stat_activity WHERE state = 'active' AND query = \(quoted)"
        )) != [[.int(1)]] {
            guard ContinuousClock.now < deadline else {
                Issue.record("the statement never ran")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A connection that drops while a statement runs, with no message from
    /// the server, fails the statement on the client.
    @Test(arguments: [RelayDrop.close, .reset])
    func aConnectionThatDropsMidReadIsALostConnection(drop: RelayDrop) async throws {
        let server = TestServer.postgres!
        let relay = try DroppingRelay(host: server.host, port: server.port)
        let port = try await relay.start()
        defer { relay.stop() }
        let connection = try await PostgresDriverConnection(config: config(port: port))
        let admin = try await PostgresDriverConnection(config: config())
        defer { Task { await connection.close(); await admin.close() } }
        // Long enough to stay running through the wait below on a loaded
        // machine; the client fails at once on the drop either way.
        let statement = "SELECT pg_sleep(15), '\(Self.probe) \(drop)'"

        let running = Task { try await drain(connection.execute(statement)) }
        try await waitUntilRunning(statement, on: admin)
        relay.drop(drop)
        let error = await #expect(throws: DriverError.self) {
            try await within { try await running.value }
        }
        // The backend learns of the drop only when it next writes, after its
        // sleep, so it is ended here.
        let quoted = "'" + statement.replacingOccurrences(of: "'", with: "''") + "'"
        try await drain(admin.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE query = \(quoted)"))

        guard case .connectionLost(let detail)? = error else {
            Issue.record("not a lost connection: \(String(describing: error))")
            return
        }
        #expect(debugText(in: detail).isEmpty, "\(detail)")
    }

    /// Waits, at most 10 s, until PostgresNIO has seen `connection` close.
    private func waitUntilClosed(_ connection: PostgresDriverConnection) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while await !connection.connectionClosedForTesting {
            guard ContinuousClock.now < deadline else {
                Issue.record("the connection never saw its backend go")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The text of a lost connection; nil for any other error. A lost
    /// connection the read-only path reports as `readOnlyUnavailable` is
    /// nil too: the in-app assistant would then ask for an approval card as
    /// if the server could not run read-only, and the MCP helper would say
    /// that it could not open a read-only session.
    private func lostConnection(_ error: DriverError?) -> String? {
        if case .connectionLost(let detail)? = error { return detail }
        return nil
    }

    /// `pg_terminate_backend` with a timeout returns once the backend has
    /// exited (https://www.postgresql.org/docs/16/functions-admin.html#FUNCTIONS-ADMIN-SIGNAL),
    /// and the driver's connection then sees its socket close. Every way the
    /// driver sends a statement answers at once afterwards with a lost
    /// connection, the read-only setup and a read-only statement included;
    /// each is bounded, so a statement that waits forever fails the test.
    @Test func aConnectionWhoseBackendWasTerminatedAnswersAtOnce() async throws {
        let connection = try await PostgresDriverConnection(config: config())
        let readOnly = try await PostgresDriverConnection(config: config())
        let unprepared = try await PostgresDriverConnection(config: config())
        let admin = try await PostgresDriverConnection(config: config())
        defer { Task { await connection.close(); await readOnly.close(); await unprepared.close(); await admin.close() } }
        try await readOnly.prepareReadOnly()
        for pid in [connection.debugBackendPID, readOnly.debugBackendPID, unprepared.debugBackendPID] {
            let pid = try #require(pid)
            #expect(try await drain(admin.execute("SELECT pg_terminate_backend(\(pid), 10000)")) == [[.bool(true)]])
        }
        try await waitUntilClosed(connection)
        try await waitUntilClosed(readOnly)
        try await waitUntilClosed(unprepared)

        let executed = await #expect(throws: DriverError.self) {
            try await within { try await drain(connection.execute("SELECT '\(Self.probe)'")) }
        }
        let listed = await #expect(throws: DriverError.self) {
            try await within { try await connection.queryAll("SELECT '\(Self.probe)'") }
        }
        let read = await #expect(throws: DriverError.self) {
            try await within {
                try await drain(readOnly.executeReadOnly("SELECT '\(Self.probe)'", timeout: .seconds(5)))
            }
        }
        let prepared = await #expect(throws: DriverError.self) {
            try await within { try await unprepared.prepareReadOnly() }
        }
        let answered = try await within { await connection.ping() }

        for (path, error) in [("execute", executed), ("queryAll", listed), ("read-only", read), ("read-only setup", prepared)] {
            let detail = lostConnection(error)
            #expect(detail != nil, "\(path): \(String(describing: error))")
            #expect(debugText(in: detail ?? "").isEmpty, "\(path): \(detail ?? "")")
        }
        #expect(answered == false)
    }

    @Test func aLimitOfTheServerAndACancelByAnotherSessionAreFailures() async throws {
        let connection = try await PostgresDriverConnection(config: config())
        let other = try await PostgresDriverConnection(config: config())
        defer { Task { await connection.close(); await other.close() } }
        let pid = try #require(connection.debugBackendPID)
        let sleeping = Task { try await drain(connection.execute("SELECT pg_sleep(60)")) }
        try await until {
            (try? await drain(other.execute(
                "SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE pid = \(pid) AND query LIKE 'SELECT pg_sleep%' AND state = 'active'"
            )))?.isEmpty == false
        }
        let cancelled = await #expect(throws: DriverError.self) { try await sleeping.value }
        try await drain(connection.execute("SET statement_timeout = '200ms'"))
        let executed = await #expect(throws: DriverError.self) { try await drain(connection.execute("SELECT pg_sleep(60)")) }
        let listed = await #expect(throws: DriverError.self) { try await connection.queryAll("SELECT pg_sleep(60)") }
        for (path, error) in [("cancelled by another session", cancelled), ("execute", executed), ("queryAll", listed)] {
            guard case .queryFailed(_, nil, let fields?)? = error, fields.code == "57014" else {
                Issue.record("\(path): \(String(describing: error))")
                continue
            }
        }
    }

    @Test func aDuplicateKeyNamesItsConstraintAndTable() async throws {
        let connection = try await PostgresDriverConnection(config: config())
        defer { Task { await connection.close() } }
        try await drain(connection.execute("CREATE TEMP TABLE twice (email text CONSTRAINT one_each UNIQUE)"))
        try await drain(connection.execute("INSERT INTO twice VALUES ('ann@example.com')"))
        let error = await #expect(throws: DriverError.self) {
            try await drain(connection.execute("INSERT INTO twice VALUES ('ann@example.com')"))
        }
        guard case .queryFailed(_, nil, let fields?)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(fields.code == "23505")
        #expect(fields.detail?.contains("ann@example.com") == true)
        #expect(fields.table == "twice")
        #expect(fields.constraint == "one_each")
        #expect(error?.localizedDescription.contains("example.com") == false)
    }

    /// The extended query protocol counts parameters in 16 bits
    /// (https://www.postgresql.org/docs/16/protocol-message-formats.html,
    /// Bind), and PostgresNIO 1.33.0 refuses a query with more than 65535
    /// binds before sending it, with a `PSQLError` that has no server
    /// information. The connection stays usable.
    @Test func moreBindsThanTheProtocolCountsIsAClientErrorThatNamesOnlyItsCode() async throws {
        let readOnly = try await PostgresDriverConnection(config: config())
        defer { Task { await readOnly.close() } }
        try await readOnly.prepareReadOnly()
        let parameters = Array(repeating: SQLParameter.text(Self.probe), count: 65_536)

        let error = await #expect(throws: DriverError.self) {
            try await drain(readOnly.executeReadOnly("SELECT '\(Self.probe)'", parameters: parameters, timeout: .seconds(30)))
        }

        guard case .queryFailed(let message, nil, _)? = error else {
            Issue.record("not a failed query: \(String(describing: error))")
            return
        }
        #expect(message == "PostgreSQL client error: tooManyParameters")
        #expect(debugText(in: message).isEmpty, "\(message)")
        #expect(try await drain(readOnly.executeReadOnly("SELECT 1", timeout: .seconds(30))) == [[.int(1)]])
    }
}

@Suite("Postgres password forms")
struct PostgresPasswordFormsTests {
    /// `==` would take the two spellings of a letter for one.
    private func bytes(_ password: String?) -> [[UInt8]?] {
        PostgresDriverConnection.passwordForms(password).map { form in form.map { Array($0.utf8) } }
    }

    @Test(arguments: ["", "secret", "m\u{1EAD}t kh\u{1EA9}u", "bell\u{7}"])
    func aPasswordIsSentOnceWhenItHasOneForm(password: String) {
        #expect(bytes(password) == [Array(password.utf8)])
        #expect(bytes(nil) == [nil])
    }

    @Test(arguments: [("a\u{2163}", "aIV"), ("no\u{A0}break", "no break"), ("ma\u{302}\u{323}t", "m\u{1EAD}t")])
    func theFormThatSCRAMTakesComesFirst(typed: String, prepared: String) {
        #expect(bytes(typed) == [Array(prepared.utf8), Array(typed.utf8)])
    }
}
