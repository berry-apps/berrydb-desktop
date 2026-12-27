import BerryDriverKit
import BerryDriverTestKit
import Foundation
import MySQLNIO
import NIOCore
import NIOPosix
import NIOSSL
import Testing

@testable import BerryDriverMySQL

/// Runs without a server, so the mapping is checked on every run; the live
/// suites that end a connection run only where a server is configured.
@Suite("MySQL closed connection")
struct MySQLClosedConnectionTests {
    /// A statement fails with one of these only when its connection is gone;
    /// `MySQLDriverConnection.lostConnection(_:)` says where each comes from.
    /// A query error here would read as a statement the server refused, and
    /// the read-only path would report the server as unable to run
    /// read-only.
    @Test func anErrorOfAClosedConnectionIsALostConnection() {
        let errors: [any Error] = [
            MySQLError.closed,
            ChannelError.ioOnClosedChannel,
            NIOSSLError.uncleanShutdown,
            NIOSSLError.shutdownFailed(.syscallError),
            NIOSSLError.readInInvalidTLSState,
            BoringSSLError.syscallError,
            IOError(errnoCode: ECONNRESET, reason: "read(descriptor:pointer:size:)"),
        ]
        for error in errors {
            let mapped = MySQLDriverConnection.mapError(error)
            guard case .connectionLost = mapped else {
                Issue.record("\(error): expected a lost connection, got \(mapped)")
                continue
            }
        }
    }

    /// The server ends a session the same way with and without TLS, so both
    /// read the same.
    @Test func aConnectionLostOverTLSReadsLikeOneLostWithoutIt() {
        let overTLS = MySQLDriverConnection.mapError(NIOSSLError.uncleanShutdown)
        let plain = MySQLDriverConnection.mapError(MySQLError.closed)
        #expect(overTLS.localizedDescription == plain.localizedDescription)
    }

    /// The socket's own reason tells a reset from a timeout.
    @Test func aSocketErrorKeepsItsReason() {
        let mapped = MySQLDriverConnection.mapError(IOError(errnoCode: ETIMEDOUT, reason: "read"))
        guard case .connectionLost(let detail) = mapped else {
            Issue.record("expected a lost connection, got \(mapped)")
            return
        }
        #expect(detail.contains("errno: \(ETIMEDOUT)"), "\(detail)")
    }

    /// A limit set on the server and a KILL by somebody else end a statement
    /// with the numbers a cancel or the app's own limit does.
    @Test(arguments: [1317, 3024, 1969] as [UInt16])
    func onlyAStopFromHereIsACancel(number: UInt16) throws {
        var payload = ByteBuffer(bytes: [0xFF])
        payload.writeInteger(number, endianness: .little)
        payload.writeString("#70100Query execution was interrupted")
        var packet = MySQLPacket(payload: payload)
        let error = MySQLError.server(try .decode(from: &packet, capabilities: .clientDefault))
        guard case .cancelled = MySQLDriverConnection.mapError(error),
              case .queryFailed(let message, _, _) = MySQLDriverConnection.mapError(error, isOwnStop: false) else {
            Issue.record("mapped otherwise")
            return
        }
        #expect(message.contains("Query execution was interrupted"))
    }

    /// A wait for a lock that ran out is a limit of the server; a deadlock is not.
    @Test(arguments: [(1205, true), (1213, false)] as [(UInt16, Bool)])
    func aLockWaitThatRanOutIsAStop(number: UInt16, isStop: Bool) throws {
        var payload = ByteBuffer(bytes: [0xFF])
        payload.writeInteger(number, endianness: .little)
        payload.writeString("#HY000Try restarting transaction")
        var packet = MySQLPacket(payload: payload)
        let error = MySQLError.server(try .decode(from: &packet, capabilities: .clientDefault))
        #expect(MySQLDriverConnection.mapError(error).isStopByServer == isStop)
    }

    /// MySQLNIO has kinds of its own for two errors and drops their numbers.
    @Test(arguments: [
        (MySQLError.duplicateEntry("Duplicate entry '7' for key 'PRIMARY'"), 1062, "23000", nil),
        (.invalidSyntax("You have an error … near 'WHER name = 'x' LIMIT 1000' at line 12"), 1064, "42000",
         .rest("WHER name = 'x' LIMIT 1000", line: 12)),
        (.invalidSyntax("… near '' at line 1"), 1064, "42000", .rest("", line: 1)),
        (.invalidSyntax("Query was empty"), 1064, "42000", nil),
    ] as [(MySQLError, Int32, String, ErrorPlace?)])
    func aFailureHasItsNumberAndPlace(error: MySQLError, number: Int32, state: String, place: ErrorPlace?) {
        guard case .queryFailed(let message, let code, let fields?) = MySQLDriverConnection.mapError(error) else {
            Issue.record("no fields")
            return
        }
        #expect(!message.hasPrefix("MySQL error"))
        #expect(code == number && fields.sqlState == state && fields.place == place)
    }

    /// The statement is given while the connection still looks open, and
    /// reaches the event loop right after the end.
    @Test func aStatementGivenAsTheConnectionEndsIsAnswered() async throws {
        let stub = try await MySQLStatementStubServer()
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: stub.port)
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        // From another thread the connect can miss the server's greeting and
        // never end; `MySQLDriverConnection.makeRawConnection` says how.
        let connection = try await loop.flatSubmit {
            MySQLConnection.connect(
                to: address, username: "berry", database: "berry",
                password: "secret", tlsConfiguration: nil, on: loop)
        }.get()
        let answer = Self.statement(givenAsItEnds: connection)
        let error = await #expect(throws: (any Error).self) { try await within { _ = try await answer.get() } }
        try await stub.stop()
        guard case .connectionLost? = error.map({ MySQLDriverConnection.mapError($0) }) else {
            Issue.record("expected a lost connection, got \(String(describing: error))")
            return
        }
    }

    private static func statement(givenAsItEnds connection: MySQLConnection) -> EventLoopFuture<[MySQLRow]> {
        let (isHeld, goesOn) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        connection.eventLoop.execute {
            isHeld.signal()
            goesOn.wait()
            connection.channel.close(promise: nil)
        }
        isHeld.wait()
        defer { goesOn.signal() }
        return connection.simpleQuery("SELECT 1")
    }

    @Test func anErrorOfAnOpenConnectionIsAFailedStatement() {
        let errors: [any Error] = [
            MySQLError.invalidSyntax("near 'uncleanShutdown'"), MySQLError.duplicateEntry("closed"), MySQLError.protocolError,
            NIOSSLError.unableToValidateCertificate,
        ]
        for error in errors {
            let mapped = MySQLDriverConnection.mapError(error)
            guard case .queryFailed = mapped else {
                Issue.record("\(error): expected a failed statement, got \(mapped)")
                continue
            }
        }
    }
}

/// A connection that ends while a statement runs, on every server of
/// `TestServer.mysqlFamily`; skipped when none is set. The statements go
/// through `queryAll`, the text protocol: when a connection ends during a
/// prepared statement, a debug build of MySQLNIO 1.10.0 stops the process
/// with "Statement not closed" (`MySQLQueryCommand`).
@Suite("MySQL connection lost during a statement", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLLostConnectionLiveTests {
    /// How a connection is set up and how the relay then ends it.
    enum Cut: CaseIterable {
        case tlsClose, tlsReset, plainClose, plainReset

        var tlsMode: TLSMode {
            switch self {
            case .tlsClose, .tlsReset: .require
            case .plainClose, .plainReset: .disable
            }
        }

        var drop: RelayDrop {
            switch self {
            case .tlsClose, .plainClose: .close
            case .tlsReset, .plainReset: .reset
            }
        }
    }

    private func open(_ server: TestServer, tlsMode: TLSMode, port: Int? = nil) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "lost-connection", host: port == nil ? server.host : "127.0.0.1",
            port: port ?? server.port, username: server.username, password: server.password,
            database: server.database, tlsMode: tlsMode
        ))
    }

    /// The sessions whose running statement holds `marker`, `admin`'s own
    /// left out.
    private func sessions(running marker: String, on admin: MySQLDriverConnection) async throws -> [Int64] {
        try await admin.queryAll(
            "SELECT ID FROM information_schema.processlist WHERE ID <> CONNECTION_ID() AND INFO LIKE '%\(marker)%'"
        ).compactMap { if case .int(let id)? = $0.first { id } else { nil } }
    }

    /// Runs a statement on `connection`, calls `end` with its session's ID
    /// once the server runs it, and returns what the statement failed with.
    /// The statement sleeps for a minute, so it is still running then, and
    /// a session the server has not ended by itself is ended here.
    private func failure(
        of connection: MySQLDriverConnection, admin: MySQLDriverConnection, endedBy end: (Int64) async throws -> Void
    ) async throws -> DriverError? {
        let marker = "berry-lost-probe-" + UUID().uuidString.prefix(8).lowercased()
        let running = Task { try await connection.queryAll("SELECT SLEEP(60), '\(marker)'") }
        let deadline = ContinuousClock.now + .seconds(30)
        var ids = try await sessions(running: marker, on: admin)
        while ids.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            ids = try await sessions(running: marker, on: admin)
        }
        try await end(try #require(ids.first, "the statement never ran"))
        let error = await #expect(throws: DriverError.self) {
            try await within { _ = try await running.value }
        }
        for id in try await sessions(running: marker, on: admin) {
            _ = try? await admin.queryAll("KILL \(id)")
        }
        return error
    }

    private func expectLost(_ error: DriverError?) {
        guard case .connectionLost? = error else {
            Issue.record("not a lost connection: \(String(describing: error))")
            return
        }
    }

    /// KILL without QUERY ends the session and its statement
    /// (https://dev.mysql.com/doc/refman/8.4/en/kill.html,
    /// https://mariadb.com/kb/en/kill/).
    @Test(arguments: TestServer.mysqlFamily, [TLSMode.require, .disable])
    func aSessionTheServerEndsIsALostConnection(server: TestServer, tlsMode: TLSMode) async throws {
        let connection = try await open(server, tlsMode: tlsMode)
        let admin = try await open(server, tlsMode: tlsMode)
        defer { Task { await connection.close(); await admin.close() } }

        let error = try await failure(of: connection, admin: admin) { id in
            _ = try await admin.queryAll("KILL \(id)")
        }

        expectLost(error)
    }

    /// The network, not the server, ends the connection.
    @Test(arguments: TestServer.mysqlFamily, Cut.allCases)
    func aConnectionTheNetworkEndsIsALostConnection(server: TestServer, cut: Cut) async throws {
        let relay = try DroppingRelay(host: server.host, port: server.port)
        let port = try await relay.start()
        defer { relay.stop() }
        let connection = try await open(server, tlsMode: cut.tlsMode, port: port)
        let admin = try await open(server, tlsMode: cut.tlsMode)
        defer { Task { await connection.close(); await admin.close() } }

        let error = try await failure(of: connection, admin: admin) { _ in relay.drop(cut.drop) }

        expectLost(error)
    }
}
