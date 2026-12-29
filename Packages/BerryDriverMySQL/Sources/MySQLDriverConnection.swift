import BerryDriverKit
import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import MySQLNIO
import struct os.OSAllocatedUnfairLock

/// What a cancel needs from outside the actor: MySQL cancels a statement
/// with `KILL QUERY <connection_id>` sent on a second connection, so the box
/// keeps the connection ID and the turn of the stream whose statement runs.
final class MySQLCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _connectionID: UInt64?
    private var running: StatementTurn?
    /// Whether the running statement was asked to stop.
    private var cancelAsked = false
    /// The statement a cancel is being sent for.
    private var cancelling: StatementTurn?
    private var killOnItsWay = false
    private var waitingForKill: CheckedContinuation<Void, Never>?
    private var _cancelLimit = Duration.seconds(60)
    private var _cancelsSent = 0
    private var closed = false
    /// Whether the cancel under way has no connection to send its KILL on:
    /// its connect was refused, and it waits to make another.
    private var cancelLacksConnection = false
    let config: ConnectionConfig

    init(config: ConnectionConfig) { self.config = config }

    /// The connection id of this connection's session, or nil once the
    /// connection closed and the id names no session of its own. A cancel
    /// still reads `connectionID`.
    var sessionConnectionID: UInt64? {
        lock.withLock { closed ? nil : _connectionID }
    }

    func markClosed() {
        lock.withLock { closed = true }
    }

    var connectionID: UInt64? {
        get { lock.withLock { _connectionID } }
        set { lock.withLock { _connectionID = newValue } }
    }

    /// Records the statement of the stream whose turn is `owner` as running
    /// until `ended(by:)`.
    func started(by owner: StatementTurn) {
        lock.withLock {
            running = owner
            cancelAsked = false
        }
    }

    /// Records the statement as ended and returns once no KILL for it is on
    /// its way: one that reached the server later would end whatever the
    /// connection runs by then, the COMMIT of a read-only statement or the
    /// next statement. Such a KILL is answered, or given up
    /// (`MySQLDriverConnection.ask(_:on:)`), in bounded time.
    func ended(by owner: StatementTurn) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let mustWait = lock.withLock {
                if running === owner { running = nil }
                if killOnItsWay { waitingForKill = continuation }
                return killOnItsWay
            }
            if !mustWait { continuation.resume() }
        }
    }

    /// Asks the running statement to stop. Returns the connection to send
    /// the cancel to and the turn whose statement it is for; nil when no
    /// statement runs, `owner` is given and the statement running is not its
    /// own, no connection ID is known, or a cancel for the statement is
    /// already being sent. The caller calls `cancelFinished(for:)` once it
    /// stops sending. The target holds the turn, so no later stream's turn
    /// can take its address and pass for it in `isRunning(_:)`.
    func startCancel(of owner: StatementTurn? = nil) -> (connectionID: UInt64, owner: StatementTurn)? {
        lock.withLock {
            guard let running else { return nil }
            if let owner, owner !== running { return nil }
            cancelAsked = true
            guard let connectionID = _connectionID, cancelling !== running else { return nil }
            cancelling = running
            cancelLacksConnection = false
            _cancelsSent += 1
            return (connectionID, running)
        }
    }

    func cancelConnection(refused: Bool) {
        lock.withLock { cancelLacksConnection = refused }
    }

    func cancelFinished(for owner: StatementTurn) {
        lock.withLock {
            if cancelling === owner { cancelling = nil }
        }
    }

    /// Whether a cancel is still being sent for the statement running.
    private var isCancelling: Bool {
        lock.withLock { running != nil && cancelling === running && !cancelLacksConnection }
    }

    /// Returns once the cancel under way, if there is one, has ended its
    /// statement or given up, or `limit` has passed. A cancel whose
    /// connection was refused is not waited for: nothing says when a server
    /// at its connection limit takes the next one, and every close would
    /// wait out `limit` there.
    func cancelSettled(within limit: Duration) async {
        guard isCancelling else { return }
        // A task of its own, so that a cancelled caller waits as well.
        await Task {
            let deadline = ContinuousClock.now + limit
            while isCancelling, ContinuousClock.now < deadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }.value
    }

    /// Whether the statement of the stream whose turn is `owner` still runs
    /// and `markClosed()` was not called.
    func isRunning(_ owner: StatementTurn) -> Bool {
        lock.withLock { running === owner && !closed }
    }

    /// Whether the statement of the stream whose turn is `owner` was asked to
    /// stop.
    func isCancelAsked(of owner: StatementTurn) -> Bool {
        lock.withLock { running === owner && cancelAsked }
    }

    /// False when the statement of the stream whose turn is `owner` no longer
    /// runs, and the KILL must not be sent. After true, `ended(by:)` waits
    /// until `killAnswered()`.
    func startKill(for owner: StatementTurn) -> Bool {
        lock.withLock {
            guard running === owner, !closed else { return false }
            killOnItsWay = true
            return true
        }
    }

    func killAnswered() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            killOnItsWay = false
            defer { waitingForKill = nil }
            return waitingForKill
        }
        waiting?.resume()
    }

    /// How long one cancel goes on asking the server. A KILL ends nothing
    /// while the statement's text is still being sent or prepared, which
    /// takes the time of a long text over a slow link, and a minute is ample
    /// for that. A statement that runs on after a minute of KILLs is undoing
    /// its changes or is where the server does not look for one, and more of
    /// them would only keep a second connection open. Stop pressed after
    /// that starts another cancel.
    var cancelLimit: Duration {
        get { lock.withLock { _cancelLimit } }
        set { lock.withLock { _cancelLimit = newValue } }
    }

    /// How many cancels were started, counted before the second connection
    /// is opened, so a test without a server can tell whether one was. A
    /// cancel asked for while one for the same statement is being sent, and
    /// a KILL sent again, are not counted.
    var cancelsSent: Int { lock.withLock { _cancelsSent } }
}

public actor MySQLDriverConnection: StatementBoundingConnection, ServerSessionIdentifying, DatabaseSwitching,
    CurrentDatabaseAnnouncing, TransactionStateProbing, ParameterBinding, WholeDefinitionReading {
    public nonisolated let id = UUID()

    private var connection: MySQLConnection
    private let config: ConnectionConfig
    private nonisolated let cancelBox: MySQLCancelBox
    private nonisolated let readGate = ReadGate()
    private nonisolated let loop: any EventLoop
    private var isClosed = false
    /// How the server sets a variable for one statement, learned from its
    /// version the first time it matters.
    private var perStatementForm: PerStatementForm?
    /// What `writesColumnsInANSI()` found, once the server answered.
    private var knownToWriteColumns: Bool?
    /// Set by `boundEachStatement(by:)`.
    private var statementTimeout: Duration?
    /// The app limits the time of the statements here, by itself or, on an
    /// old server, with a setting of the session, so running into a limit is
    /// no failure the server decided on.
    private var isLimitedByApp = false
    /// What the read-only path's placeholder count knows of the session, as
    /// `prepareReadOnly()` read it. A connection never prepared counts as
    /// the server's default session reads.
    private var placeholderSession = MySQLPlaceholders.Session.serverDefault
    /// Held by each statement `execute(_:)` sends, and by a read-only
    /// statement from its first control statement to its COMMIT. Two
    /// read-only statements never share one transaction, since the COMMIT of
    /// one would leave the other running in none, and no plain statement
    /// runs inside a read-only one's transaction. A cancel goes only to the
    /// statement that holds the turn (`StatementTurn`): MySQLNIO queues a
    /// connection's statements of its own accord (`MySQLConnectionHandler`,
    /// 1.10.0), and `KILL QUERY` would end whichever one runs.
    /// `prepareReadOnly()` and `setDatabase(_:)` take it too; `ping()`,
    /// `queryAll(_:)` and the introspector do not. A
    /// holder never awaits `execute(_:)` or `executeReadOnly`, because the
    /// turn is not reentrant: the read-only path sends its statement through
    /// `stream`, not `run`.
    private let turn = ConnectionTurn()
    /// Awaited between a read-only statement's preamble and the statement.
    /// That window is a few round trips wide and nothing on the server can
    /// hold it open, so this is how a test lands a cancel in it.
    private var afterReadOnlyPreamble: (@Sendable () async -> Void)?
    /// Awaited just before a statement that holds the turn is sent, with
    /// the text sent, so a test without a server can hold a statement where
    /// the driver counts it as running.
    private var beforeStatement: (@Sendable (String) async -> Void)?
    /// Statements sent again over the text protocol after the server would
    /// not prepare them. A retry that fails again ends with an error like
    /// the first attempt's, so this is how a test tells the two apart.
    private(set) var textProtocolRetries = 0

    private enum CurrentDatabase {
        case known(String?)
        /// A statement that may have changed it ran since it was read.
        case unknown
    }

    /// The current database, so that a result can say where it was read
    /// without a round trip for each statement.
    private var current: CurrentDatabase { didSet { announce() } }
    /// The user has a transaction open. Kept only for read-only mode.
    private var holdsTransaction = false

    /// `@@sql_mode` as last read, nil when a statement of the user can have
    /// changed it since. Used only by who has the turn.
    private var sessionMode: String?
    /// What it was before `readDefinitionsWhole` changed it.
    private var givenMode: String?

    /// The time zone of the session, nil while it is not certain which one it
    /// is.
    private var sessionZone: MySQLSessionZone?
    /// What the server calls it, also where that is no certain zone.
    private var zoneName: String?
    /// A statement that may have changed it ran since it was read. Stays
    /// false on a server that does not know the variables.
    private var isZoneUnread = false
    private var knowsZoneVariables = false
    private nonisolated let announced = OSAllocatedUnfairLock(initialState: CurrentDatabase.unknown)
    /// Whether names that differ in case are one database, once read.
    private var ignoresDatabaseCase: Bool?

    /// What this connection puts in front of each statement (`comment(for:)`).
    private nonisolated let comment: String

    static let batchSize = 500
    /// A batch ends early once its cells hold this many bytes, so that a few
    /// batches of long values do not take gigabytes.
    static let batchBytes = 1 << 20
    private static let logger: Logger = {
        var logger = Logger(label: "berrydb.driver.mysql")
        logger.logLevel = .error
        return logger
    }()

    public init(config: ConnectionConfig) async throws {
        try await self.init(config: config, connectTimeout: Self.connectTimeout)
    }

    /// `connectTimeout` is a parameter so a test can bound a connect to a
    /// silent server in milliseconds, and `loop` so it can put two
    /// connections on one event loop.
    init(
        config: ConnectionConfig, connectTimeout: Duration = connectTimeout, on loop: (any EventLoop)? = nil
    ) async throws {
        self.config = config
        self.comment = Self.comment(for: config)
        self.current = .known(config.database.flatMap { $0.isEmpty ? nil : $0 })
        self.cancelBox = MySQLCancelBox(config: config)
        let connection = try await Self.makeRawConnection(config, within: connectTimeout, on: loop)
        self.connection = connection
        self.loop = connection.eventLoop
        await Self.shareLoop(connection, gate: readGate)
        await refreshConnectionID()
        announce()
        guard config.isReadOnly else { return }
        do {
            try await requireReadOnlyMode()
        } catch {
            await close()
            throw error
        }
    }

    /// Connections, and the SSH tunnel, share the event loops of one group,
    /// and a loop that is busy with one keeps the others on it waiting. A
    /// login takes several answers of the server, each of which waits for
    /// the loop to come round. By default swift-nio 2.106.1 reads up to four
    /// buffers of at most 64 KB before it turns to the next connection
    /// (`BaseSocketChannel.maxMessagesPerRead`), and every row in them is
    /// taken apart on the loop. One buffer costs one more `kevent` call for
    /// each 64 KB.
    ///
    /// Neither step can fail except on a channel that has closed, and then
    /// the next statement says so.
    private static func shareLoop(_ connection: MySQLConnection, gate: ReadGate) async {
        try? await connection.channel.setOption(.maxMessagesPerRead, value: 1).get()
        try? await connection.channel.pipeline.addHandler(gate, position: .first).get()
    }

 /// Client TLS config for the verifying modes. A custom CA replaces
    /// the trust store; verifyCA drops hostname checking for IP-reached servers.
    static func verifyingTLS(mode: TLSMode, caCertPath: String?) -> TLSConfiguration {
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.certificateVerification = mode == .verifyFull ? .fullVerification : .noHostnameVerification
        if let caCertPath {
            tls.trustRoots = .file(caCertPath)
        }
        return tls
    }

    /// Mutual TLS: attach the client certificate chain + key when both
    /// paths are set. Applies to every TLS mode except `disable`. A file
    /// that cannot be read or parsed fails the connection with its path and
    /// the reason, instead of connecting without the identity the profile
    /// asks for.
    static func applyClientIdentity(_ tls: inout TLSConfiguration, config: ConnectionConfig) throws {
        guard let certPath = config.clientCertPath, !certPath.isEmpty,
              let keyPath = config.clientKeyPath, !keyPath.isEmpty else { return }
        let certPEM = try ClientIdentityFile.read(certPath, role: .certificate)
        let chain: [NIOSSLCertificate]
        do {
            chain = try NIOSSLCertificate.fromPEMBytes(certPEM)
        } catch {
            throw ClientIdentityFile.unparsable(certPath, role: .certificate, pem: certPEM, error: error)
        }
        guard !chain.isEmpty else {
            throw ClientIdentityFile.unparsable(certPath, role: .certificate, pem: certPEM, error: nil)
        }
        let keyPEM = try ClientIdentityFile.read(keyPath, role: .key)
        let key: NIOSSLPrivateKey
        do {
            key = try NIOSSLPrivateKey(bytes: keyPEM, format: .pem)
        } catch {
            throw ClientIdentityFile.unparsable(keyPath, role: .key, pem: keyPEM, error: error)
        }
        tls.certificateChain = chain.map { .certificate($0) }
        tls.privateKey = .privateKey(key)
    }

    /// What the configuration of the connection adds to every TLS mode.
    static func applySettings(_ tls: inout TLSConfiguration, config: ConnectionConfig) throws {
        try applyClientIdentity(&tls, config: config)
        if let limit = config.longestTLSClose { tls.shutdownTimeout = TimeAmount(limit) }
    }

    /// What holds the sign-in to the remembered certificates; nil without one.
    static func knownServerTLS(for config: ConnectionConfig) throws -> (configuration: TLSConfiguration, serverName: String?)? {
        guard !config.trustedCertificates.isEmpty else { return nil }
        guard let check = config.trustedCertificates.libraryCheck else {
            throw DriverError.connectionFailed(ServerQuestion.certificateNotUsable)
        }
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.certificateVerification = check.name == nil ? .noHostnameVerification : .fullVerification
        let roots = try check.roots.map { try NIOSSLCertificate(bytes: Array($0), format: .der) }
        if !check.addsSystemRoots {
            tls.trustRoots = .certificates(roots)
        } else if !roots.isEmpty {
            tls.additionalTrustRoots = [.certificates(roots)]
        }
        // SwiftNIO SSL takes no address as the name and then checks the one
        // it is connected to.
        let name = try check.name ?? config.sniServerName(checksHostName: false)
        return (tls, name.flatMap { ConnectionConfig.isIPAddress($0) ? nil : $0 })
    }

    /// Where the driver dials and the name it sends and checks in TLS.
    /// Through an SSH tunnel `host` is the tunnel's local end while the
    /// certificate names the profile's host; MySQLNIO 1.9.1 takes the two
    /// apart, a `SocketAddress` to dial and a `serverHostname` it hands to
    /// `NIOSSLClientHandler` (MySQLConnection.swift, MySQLConnectionHandler.swift).
    static func endpoint(for config: ConnectionConfig) throws -> (host: String, port: Int, serverHostname: String?) {
        guard let host = config.host else {
            throw DriverError.connectionFailed("Missing host")
        }
        let serverHostname: String?
        if config.tlsMode == .disable {
            serverHostname = nil
        } else if let known = try knownServerTLS(for: config) {
            serverHostname = known.serverName
        } else {
            serverHostname = try config.sniServerName(checksHostName: config.tlsMode == .verifyFull)
        }
        return (host, config.port ?? 3306, serverHostname)
    }

    /// The TLS configuration MySQLNIO gets for the profile, nil with TLS
    /// off. MySQLNIO asks for TLS only when the server's greeting offers it,
    /// so `prefer` and `require` send the same configuration; they differ in
    /// the `enforceTLS` argument `makeRawConnection` passes to
    /// `MySQLConnection.connect`, which stops the plaintext fallback.
    static func tlsConfiguration(for config: ConnectionConfig) throws -> TLSConfiguration? {
        if var known = try knownServerTLS(for: config)?.configuration {
            try Self.applySettings(&known, config: config)
            return known
        }
        switch config.tlsMode {
        case .disable:
            return nil
        case .prefer, .require:
            var configTLS = TLSConfiguration.makeClientConfiguration()
            configTLS.certificateVerification = .none
            try Self.applySettings(&configTLS, config: config)
            return configTLS
        case .verifyCA, .verifyFull:
            // Verify the chain against the system trust store or a custom CA;
            // verifyCA additionally skips the hostname check.
            var verifying = Self.verifyingTLS(mode: config.tlsMode, caCertPath: config.caCertPath)
            try Self.applySettings(&verifying, config: config)
            return verifying
        }
    }

    /// Whether the profile's mode forbids a plaintext login.
    static func requiresTLS(_ mode: TLSMode) -> Bool {
        switch mode {
        case .disable, .prefer: false
        case .require, .verifyCA, .verifyFull: true
        }
    }

    private static func missingTLSMessage(_ mode: TLSMode) -> String {
        "The server did not offer TLS, and the connection profile requires it (\(mode.rawValue))."
    }

    /// The longest a connect may take, from the TCP connect through the
    /// login and the TLS check. MySQLNIO 1.10.0 bounds only the TCP connect,
    /// through `ClientBootstrap`, and nothing bounds the wait for the
    /// server's greeting or the login after it (`MySQLConnection.connect`).
    /// A full test run once waited over an hour in a connect to MariaDB
    /// while the server listed no session for it and every event loop was
    /// idle. Ten seconds is the bound the MongoDB driver sets on its
    /// connect and TLS handshake and the Redis driver on its first ping, so
    /// every driver gives up on a silent server alike, and it stays under
    /// the 15 seconds the read-only pool allows for a connect and its setup
    /// together. It equals the per-attempt TCP connect timeout of SwiftNIO's
    /// `ClientBootstrap` (swift-nio 2.106.1), so for a host that never
    /// answers the TCP connect either SwiftNIO's `ChannelError.connectTimeout`
    /// or this deadline may come first. Both reach the caller as
    /// `connectionFailed`.
    static let connectTimeout: Duration = .seconds(10)

    /// Connects, logs in and checks TLS, failing with `connectionFailed`
    /// once `limit` passes. The host name is resolved before the limit
    /// starts.
    ///
    /// The connect is not awaited past the limit, because nothing may ever
    /// end it: awaiting an `EventLoopFuture` does not respond to task
    /// cancellation, so a task group racing it against a sleep would still
    /// wait for it. The connect and its TLS check answer from the event loop
    /// and the timer from a Dispatch queue, so neither waits for a thread of
    /// the cooperative pool, which was tens of seconds late on CI
    /// (`hangLimit` in BerryDriverTestKit records the measurement), and the
    /// timer fires even when the loop never moves the connect on.
    ///
    /// A connect that succeeds after the limit closes its connection. One
    /// that never completes cannot be stopped from here: MySQLNIO creates
    /// the channel inside `MySQLConnection.connect` and hands it out only
    /// with a finished connection, so its socket stays open until the
    /// server closes it.
    ///
    /// `asCause` leaves a failure as the error it came as, for the cancel,
    /// which has to tell the failures apart (`passesByItself(_:)`).
    private static func makeRawConnection(
        _ config: ConnectionConfig, within limit: Duration = connectTimeout, on chosen: (any EventLoop)? = nil,
        asCause: Bool = false
    ) async throws -> MySQLConnection {
        let endpoint = try endpoint(for: config)
        let tls = try tlsConfiguration(for: config)

        do {
            // Through an SSH tunnel the tunnel's Unix domain socket, not its
            // TCP port: `ConnectionConfig.tunnelSocketPath` says why.
            let addresses = try config.tunnelSocketPath.map { [try SocketAddress(unixDomainSocketPath: $0)] }
                ?? addresses(of: endpoint.host, port: endpoint.port)
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MySQLConnection, any Error>) in
                let answer = ConnectAnswer(continuation)
                // `MySQLConnection.connect` must start on the event loop it is
                // given. It calls `ClientBootstrap.connect(to:)` and adds the MySQL
                // handlers in a `flatMap` on the result (mysql-nio 1.9.1 and
                // 1.10.0). Called from another thread, swift-nio 2.106.1 runs the
                // channel setup and attaches that `flatMap` callback as two
                // separate event-loop tasks. When the caller is preempted between
                // them, the loop finishes the connect and reads the server's
                // greeting into a pipeline that has no MySQL handlers yet, which
                // discards it; the handlers then wait for a greeting that already
                // came while the server waits for a login, and the connect never
                // completes. Observed on GitHub's macOS runner and, under CPU load,
                // in about 1 of 100 processes running the TLS stub-server tests. On
                // the loop, the setup runs inline and the callback is attached
                // before the task ends, and activation only registers interest in
                // reading, so no read can happen first. Remove this once a
                // mysql-nio release adds its handlers in the bootstrap's
                // `channelInitializer`, as
                // https://github.com/vapor/mysql-nio/pull/121 does.
                let loop = chosen ?? MultiThreadedEventLoopGroup.singleton.next()
                loop.flatSubmit {
                    firstReached(of: addresses[...]) { address in
                        MySQLConnection.connect(
                            to: address,
                            username: config.username ?? "root",
                            database: config.database ?? "",
                            password: config.password,
                            tlsConfiguration: tls,
                            enforceTLS: requiresTLS(config.tlsMode),
                            serverHostname: endpoint.serverHostname,
                            logger: logger,
                            on: loop
                        )
                    }
                }
                .flatMap { connection in Self.requireTLS(on: connection, config: config) }
                .flatMap { connection in MySQLLongPackets.install(on: connection, longestMessage: config.longestMessage) }
                .whenComplete { result in
                    if !answer.give(result), case .success(let late) = result {
                        // MySQLConnection asserts on deinit that its channel
                        // is closed, and over TLS the channel stays open
                        // after `close()` returns: swift-nio-ssl 2.37.2's
                        // `NIOSSLHandler` sends close_notify and closes the
                        // channel only on the server's reply or its own
                        // shutdown timeout. The callback keeps the
                        // connection alive until then.
                        late.close().whenComplete { _ in withExtendedLifetime(late) {} }
                    }
                }
                let (seconds, attoseconds) = limit.components
                let nanoseconds = Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
                DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) {
                    _ = answer.give(.failure(NoAnswer()))
                }
            }
        } catch let cause where asCause {
            throw cause
        } catch is NoAnswer {
            throw DriverError.connectionFailed(
                "No answer from the MySQL server within \(limit): the connection, greeting or login timed out."
            )
        } catch let error as DriverError {
            throw error
        } catch MySQLError.secureConnectionRequired where requiresTLS(config.tlsMode) {
            throw DriverError.connectionFailed(missingTLSMessage(config.tlsMode))
        } catch {
            throw DriverError.connectionFailed(Self.describe(error))
        }
    }

    /// Every address of `host`, in the order the system prefers. A server can
    /// listen on some of them only: `localhost` is `::1` and `127.0.0.1`, and
    /// `makeAddressResolvingHost` gives the first alone.
    static func addresses(of host: String, port: Int) throws -> [SocketAddress] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        defer { if let list { freeaddrinfo(list) } }
        var addresses: [SocketAddress] = []
        if getaddrinfo(host, String(port), &hints, &list) == 0 {
            for entry in sequence(first: list, next: { $0?.pointee.ai_next }) {
                guard let entry = entry?.pointee, let address = UnsafeRawPointer(entry.ai_addr) else { break }
                switch entry.ai_family {
                case AF_INET: addresses.append(SocketAddress(address.load(as: sockaddr_in.self), host: host))
                case AF_INET6: addresses.append(SocketAddress(address.load(as: sockaddr_in6.self), host: host))
                default: break
                }
            }
        }
        // For a name that is not found this throws the reason.
        return addresses.isEmpty ? [try .makeAddressResolvingHost(host, port: port)] : addresses
    }

    /// Dials `addresses` in turn until one takes the connection. What a server
    /// answers, such as a refused login, is not asked of the next one. An address
    /// that does not answer uses up the time of the connect. Runs on the event
    /// loop of the connections.
    private static func firstReached(
        of addresses: ArraySlice<SocketAddress>,
        dial: @escaping @Sendable (SocketAddress) -> EventLoopFuture<MySQLConnection>
    ) -> EventLoopFuture<MySQLConnection> {
        let attempt = dial(addresses[addresses.startIndex]), rest = addresses.dropFirst()
        guard !rest.isEmpty else { return attempt }
        return attempt.flatMapError { error in
            isUnreached(error) ? firstReached(of: rest, dial: dial) : attempt
        }
    }

    /// Whether no connection was made to the address.
    private static func isUnreached(_ error: any Error) -> Bool {
        guard let code = (error as? IOError)?.errnoCode else { return false }
        return [ECONNREFUSED, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN, EADDRNOTAVAIL].contains(code)
    }

    /// The deadline of a connect passed first.
    private struct NoAnswer: Error {}

    /// Whether a connect that failed with `error` can pass when it is made
    /// again with nothing changed: the server or the account is at its
    /// connection limit (errors 1040, 1203 and 1226,
    /// https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html),
    /// the server did not answer in time, or the socket was refused or
    /// reset. A refused login or a refused TLS fails the same way each
    /// time, and each try counts against an account with
    /// FAILED_LOGIN_ATTEMPTS
    /// (https://dev.mysql.com/doc/refman/8.4/en/password-management.html#failed-login-tracking).
    static func passesByItself(_ error: any Error) -> Bool {
        switch error {
        case MySQLError.server(let packet): [1040, 1203, 1226].contains(packet.errorCode.rawValue)
        case is NoAnswer, ChannelError.connectTimeout: true
        case let error as IOError: error.errnoCode == ECONNREFUSED || error.errnoCode == ECONNRESET
        default: false
        }
    }

    /// Resumes a connect's caller with whichever comes first, the connect's
    /// result or its deadline.
    private final class ConnectAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<MySQLConnection, any Error>?

        init(_ continuation: CheckedContinuation<MySQLConnection, any Error>) {
            self.continuation = continuation
        }

        /// False when another answer came first; a connection in `result`
        /// then stays the giver's to close.
        func give(_ result: Result<MySQLConnection, any Error>) -> Bool {
            let waiting: CheckedContinuation<MySQLConnection, any Error>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(with: result)
            return waiting != nil
        }
    }

    /// A second guard behind MySQLNIO's `enforceTLS`: refuses a connection
    /// that finished its login without TLS when the profile's mode requires
    /// it. Two changes would bring back the plaintext login that MySQLNIO
    /// otherwise falls back to, and both still compile: a call without the
    /// `enforceTLS` argument, which selects the overload that defaults it
    /// to false, and a nil TLS configuration for a mode that requires TLS,
    /// since `enforceTLS` acts only when a configuration is given
    /// (MySQLConnection.swift and MySQLConnectionHandler.swift, 1.10.0).
    /// This check does not depend on MySQLNIO's handshake: it reads the local
    /// pipeline, where MySQLNIO adds `NIOSSLClientHandler` once TLS is
    /// negotiated, rather than asking the server, whose answer to a query
    /// such as `SHOW STATUS LIKE 'Ssl_cipher'` a hostile server can forge.
    static func requireTLS(on connection: MySQLConnection, config: ConnectionConfig) -> EventLoopFuture<MySQLConnection> {
        guard requiresTLS(config.tlsMode) else { return connection.eventLoop.makeSucceededFuture(connection) }
        let refusal = DriverError.connectionFailed(missingTLSMessage(config.tlsMode))
        return connection.channel.pipeline.containsHandler(type: NIOSSLClientHandler.self)
            .map { _ in connection }
            .flatMapError { _ in
                // MySQLConnection asserts on deinit that its channel is closed.
                connection.close()
                    .recover { _ in }
                    .flatMapThrowing { _ -> MySQLConnection in throw refusal }
            }
    }

    /// Test hook: whether MySQLNIO has seen the connection close, so a test
    /// can wait for that before it sends a statement.
    var connectionClosedForTesting: Bool { connection.isClosed }

    /// Test hook: the connection's channel, so a test can count what it reads.
    var channelForTesting: any Channel { connection.channel }

    /// Test hook: whether the connection has stopped reading because the
    /// reader of its result is behind.
    var isReadGateShutForTesting: Bool {
        get async { (try? await loop.submit { [readGate] in readGate.isShut }.get()) ?? false }
    }

    func allowForTesting(_ allowance: ReadGate.Allowance) async {
        _ = try? await loop.submit { [readGate] in readGate.allowance = allowance }.get()
    }

    func holdBeforeStatement(_ hold: @escaping @Sendable (String) async -> Void) {
        beforeStatement = hold
    }

    /// Test hook: aims cancels at `connectionID`, for a stub server that
    /// never answers the connect's own `CONNECTION_ID()`.
    nonisolated func pointCancelForTesting(at connectionID: UInt64) {
        cancelBox.connectionID = connectionID
    }

    nonisolated var cancelsSent: Int { cancelBox.cancelsSent }

    /// Test hook: bounds each cancel started from now on by `limit`.
    nonisolated func limitCancelsForTesting(to limit: Duration) {
        cancelBox.cancelLimit = limit
    }

    /// The `CONNECTION_ID()` read at connect, which is the `ID` the process
    /// list shows for this connection
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-functions.html#function_connection-id).
    public nonisolated var serverSessionID: ServerSessionID? {
        cancelBox.sessionConnectionID.flatMap { Int64(exactly: $0) }.map { ServerSessionID($0) }
    }

    private func refreshConnectionID() async {
        do {
            // The zone comes with the ID, which costs no round trip. A server
            // in between may not know the variables.
            var row = await sessionRow()
            if row == nil { row = try await connection.simpleQuery("SELECT CONNECTION_ID() AS id").get().first }
            if let value = row?.column("id")?.int, let id = UInt64(exactly: value) {
                cancelBox.connectionID = id
            }
        } catch {
            cancelBox.connectionID = nil
        }
    }

    private static let zoneVariables = "@@SESSION.time_zone AS session_zone, @@system_time_zone AS system_zone"

    /// The ID and the time zone of the session, which `sessionZone` keeps.
    private func sessionRow() async -> MySQLRow? {
        let sql = "SELECT CONNECTION_ID() AS id, \(Self.zoneVariables)"
        guard let row = try? await connection.simpleQuery(sql).get().first else { return nil }
        if let session = row.column("session_zone")?.string, let system = row.column("system_zone")?.string {
            sessionZone = MySQLSessionZone(session: session, system: system)
            zoneName = session
            knowsZoneVariables = true
        }
        return row
    }

    /// For a statement that is about to run. The zone is read again only with
    /// the database, so what may change the zone alone forgets both. The mode
    /// is read again when a definition is.
    private func forgetSettings(before statement: String) {
        // Also a SELECT can change it, with a function that does.
        sessionMode = nil
        guard Self.mayChangeZone(statement) else { return }
        sessionZone = nil
        zoneName = nil
        isZoneUnread = knowsZoneVariables
        current = .unknown
    }

    /// The current database, and the time zone with it when that is unread.
    /// The zone is never asked for alone: a statement of the app between two
    /// of the user changes what `ROW_COUNT()`, `FOUND_ROWS()` and
    /// `@@warning_count` answer
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-functions.html).
    /// Until something else needs the database, the zone stays unknown. The
    /// caller has the turn, so no `SET` runs between question and answer.
    private func databaseAndZone() async throws -> String? {
        guard isZoneUnread else { return try await currentDatabase() }
        guard let row = try await queryAll("SELECT DATABASE() AS db, \(Self.zoneVariables)").first, row.count == 3 else { return nil }
        zoneName = row[1].displayString
        sessionZone = MySQLSessionZone(session: zoneName, system: row[2].displayString)
        isZoneUnread = false
        return row[0].displayString
    }

    /// The time zone that `statement` reads its rows in, nil when that is not
    /// certain.
    private func zoneOfRows(in statement: String) -> MySQLSessionZone? {
        Self.keepsZone(statement) ? sessionZone : nil
    }

    /// For `QueryStats.timestampZones`, after `statement` ran, when its rows
    /// were read in `zone`. The name can have been read since.
    private func timestampZones(of statement: String, readIn zone: MySQLSessionZone?) -> Set<String> {
        guard zone == nil, knowsZoneVariables else { return [] }
        return [Self.keepsZone(statement) ? zoneName ?? "" : ""]
    }

    /// What cannot change the database cannot change the time zone either,
    /// except a `SET` that begins with something else:
    /// `SET autocommit = 1, time_zone = '+07:00'`.
    static func mayChangeZone(_ statement: String) -> Bool {
        mayChangeDatabase(statement) || (leadingWord(of: statement) == "SET" && names("TIME_ZONE", in: statement))
    }

    /// Whether `statement` is one that reads its rows in the time zone the
    /// session had before it. A procedure, a prepared statement and MariaDB's
    /// `SET STATEMENT … FOR` can set another one first, and so can the hint
    /// `SET_VAR`
    /// (https://dev.mysql.com/doc/refman/8.4/en/optimizer-hints.html#optimizer-hints-set-var).
    static func keepsZone(_ statement: String) -> Bool {
        guard let first = TransactionDialect.mysql.firstWord(of: statement) else { return false }
        return ["SELECT", "WITH", "TABLE"].contains(first) && !names("SET_VAR", in: statement)
    }

    private static func names(_ word: String, in statement: String) -> Bool {
        statement.range(of: word, options: .caseInsensitive) != nil
    }

 // MARK: - Execute

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        stream(sql, in: nil)
    }

    public nonisolated func execute(_ sql: String, in database: String) -> AsyncThrowingStream<ResultEvent, Error> {
        stream(sql, in: database)
    }

    public nonisolated func execute(
        _ sql: String, binding: [TypedParameter], in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        stream(sql, parameters: binding.map(\.value), in: database)
    }

    private nonisolated func stream(
        _ sql: String, parameters: [SQLParameter] = [], in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        PacedStream.make(reading: Self.event(from:)) { writer in
            self.start(writer) {
                await self.run(sql: sql, parameters: parameters, in: database, statementTurn: $0, writer: writer)
            }
        }
    }

    /// `StatementTurn.stream` for a stream that waits for its reader.
    private nonisolated func start(
        _ writer: PacedWriter<Written>, _ body: @escaping @Sendable (StatementTurn) async -> Void
    ) {
        let turn = StatementTurn.next()
        let leave = turn.start(
            refuse: { writer.finish(throwing: DriverError.cancelled) }, stop: { self.cancelStatement(of: turn) }
        ) { await body(turn) }
        writer.onTermination { if case .cancelled = $0 { leave() } }
    }

    /// What a statement writes into its stream. Its rows are as MySQLNIO
    /// hands them over, and `event(from:)` turns their bytes into values when
    /// the stream's reader takes them, off the event loop.
    private enum Written: Sendable {
        case columns([MySQLProtocol.ColumnDefinition41])
        /// With the time zone they are in, which may be another one by the
        /// time they are read.
        case rows([MySQLRow], MySQLSessionZone?)
        case complete(QueryStats)
    }

    private static func event(from written: Written) -> ResultEvent {
        switch written {
        case .columns(let definitions):
            .columns(definitions.map { ColumnMeta(name: $0.name, declaredType: String(describing: $0.columnType)) })
        case .rows(let rows, let zone): .rows(rows.map { berryValues(from: $0, zone: zone) })
        case .complete(let stats): .complete(stats)
        }
    }

    /// Streaming accumulator for one statement. The onRow callback runs
    /// sequentially on the connection's event loop, so no lock is needed.
    private final class StreamState: @unchecked Sendable {
        private(set) var sentColumns = false
        var affectedRows: Int64?
        private var batch: [MySQLRow] = []
        private var batchBytes = 0
        /// The stream ended and its rows go nowhere. The server still sends
        /// what it had written when the cancel reached it.
        private var isUnread = false
        private let writer: PacedWriter<Written>
        private let zone: MySQLSessionZone?

        init(writer: PacedWriter<Written>, zone: MySQLSessionZone?) {
            self.writer = writer
            self.zone = zone
        }

        /// True when the row completed a batch.
        func add(_ row: MySQLRow) -> Bool {
            guard !isUnread else { return false }
            if !sentColumns {
                sentColumns = true
                writer.yield(.columns(row.columnDefinitions))
            }
            batch.append(row)
            batchBytes += row.values.reduce(0) { $0 + ($1?.readableBytes ?? 0) }
            guard batch.count >= MySQLDriverConnection.batchSize || batchBytes >= MySQLDriverConnection.batchBytes
            else { return false }
            flush()
            return true
        }

        func flush() {
            guard !batch.isEmpty else { return }
            isUnread = !writer.yield(.rows(batch, zone))
            batch = []
            batchBytes = 0
        }
    }

    private func run(
        sql statement: String, parameters: [SQLParameter], in database: String?, statementTurn: StatementTurn,
        writer: PacedWriter<Written>
    ) async {
        guard !isClosed else {
            writer.finish(throwing: DriverError.notConnected)
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        await turn.take()
        defer { turn.give() }
        guard statementTurn.begin() else {
            writer.finish(throwing: DriverError.cancelled)
            return
        }
        defer { statementTurn.end() }
        // `close()` may have started while this one waited for the turn.
        guard !isClosed else {
            writer.finish(throwing: DriverError.notConnected)
            return
        }
        // The check of the database is part of the statement for a cancel:
        // Stop pressed during it must keep the statement from being sent.
        cancelBox.started(by: statementTurn)
        var isAlone = false
        do {
            let lead = Self.leadingWord(of: statement)
            if let database {
                do {
                    try await requireDatabase(database)
                } catch {
                    // A KILL that ends one of the check's reads can look
                    // like a changed database.
                    try requireNotCancelled(statementTurn)
                    throw error
                }
            }
            if !parameters.isEmpty { try await requirePlaceholders(in: statement, for: parameters.count) }
            let zone = zoneOfRows(in: statement)
            forgetSettings(before: statement)
            isAlone = try await enterReadOnlyMode(for: statement)
            var stats = try await stream(
                bounded(statement), binds: Self.binds(for: parameters), zone: zone, owner: statementTurn, clock: clock,
                started: started, into: writer
            )
            stats.showsTimestampsInUTC = zone != nil
            if lead == "EXPLAIN", statement.uppercased().contains("ANALYZE") { try await requireWholeRun(of: statementTurn) }
            await cancelBox.ended(by: statementTurn)
            holdsTransaction = TransactionDialect.mysql.boundary(statement).map { $0 == .opens } ?? holdsTransaction
            if isAlone { try? await endOwnTransaction("COMMIT") }
            let database = Self.reads.contains(lead) || lead == "USE" ? await databaseOfLastStatement() : nil
            if lead != "USE" { stats.database = database }
            stats.timestampZones = timestampZones(of: statement, readIn: zone)
            writer.yield(.complete(stats))
            writer.finish()
        } catch {
            let isOwnStop = isLimitedByApp || isCancelled(statementTurn)
            await cancelBox.ended(by: statementTurn)
            if isAlone { try? await endOwnTransaction("ROLLBACK") }
            writer.finish(throwing: Self.mapError(error, isOwnStop: isOwnStop))
        }
    }

    /// In read-only mode, makes the session read-only again and opens a
    /// read-only transaction for `statement` alone, unless the user has one
    /// open or `statement` is about transactions. True when it opened one.
    ///
    /// The session's mode decides about a transaction the user starts and is
    /// set each time, since a stored function can change it. The transaction
    /// is for that function itself: what it changes of the session counts
    /// only for later transactions
    /// (https://dev.mysql.com/doc/refman/8.4/en/set-transaction.html).
    private func enterReadOnlyMode(for statement: String) async throws -> Bool {
        guard config.isReadOnly else { return false }
        let isAlone = !holdsTransaction && Self.takesReadOnlyTransaction(statement)
        do {
            for control in isAlone ? Self.readOnlyPreamble : Array(Self.readOnlyPreamble.prefix(1)) {
                _ = try await connection.simpleQuery(control).get()
            }
        } catch {
            throw DriverError.readOnlySetupFailure(Self.mapError(error))
        }
        return isAlone
    }

    /// Ends the transaction that `readOnlyPreamble` opened. A server that
    /// does not know the longer form gets the plain one, since a transaction
    /// left open would hold its snapshot.
    private func endOwnTransaction(_ word: String) async throws {
        do {
            _ = try await connection.simpleQuery(word + TransactionDialect.ownEnding).get()
        } catch {
            _ = try await connection.simpleQuery(word).get()
        }
    }

    /// SET TRANSACTION fails inside a transaction, so a SET gets one only
    /// when it can call a function, as `SET @a = f()` does. A call of a stored
    /// function and a subquery have parentheses, SET TRANSACTION has none.
    static func takesReadOnlyTransaction(_ statement: String) -> Bool {
        if leadingWord(of: statement) == "SET" { return statement.contains("(") }
        return !TransactionDialect.mysql.isTransactionControl(statement)
    }

    /// Sets the read-only mode of the session and reads it back. Servers
    /// before MySQL 5.7.20 and MariaDB 11.1.1 know the variable only as
    /// `tx_read_only`, and MySQL 8.0.3 removed that name
    /// (https://dev.mysql.com/doc/refman/5.7/en/server-system-variables.html#sysvar_transaction_read_only,
    /// https://mariadb.com/kb/en/server-system-variables/#transaction_read_only).
    private func requireReadOnlyMode() async throws {
        do {
            _ = try await textQuery(Self.readOnlyPreamble[0])
            var mode = try? await textQuery("SELECT @@SESSION.transaction_read_only")
            if mode == nil { mode = try await textQuery("SELECT @@SESSION.tx_read_only") }
            guard mode?.first?.first?.displayString == "1" else {
                throw DriverError.readOnlyUnavailable("transaction_read_only did not read back as on")
            }
        } catch {
            throw DriverError.readOnlySetupFailure(Self.mapError(error))
        }
    }

    /// Counted by the settings the session has now, since a `SET` before this
    /// statement can have changed how it is read.
    private func requirePlaceholders(in statement: String, for count: Int) async throws {
        let settings = try await textQuery("SELECT @@SESSION.sql_mode, @@SESSION.character_set_client")
        guard let row = settings.first, row.count == 2, let mode = Self.text(of: row[0]),
              let characterSet = Self.text(of: row[1])
        else { throw DriverError.unsupported("the session settings did not read back as text") }
        let session = MySQLPlaceholders.Session(sqlMode: mode, characterSetClient: characterSet)
        if let refusal = MySQLPlaceholders.refusal(of: statement, parameters: count, in: session) { throw refusal }
    }

    /// Throws when the statement of `owner` was cancelled. Called just before
    /// a statement is sent, because no KILL ends a statement the server does
    /// not have yet (verified against MySQL 8.4.11 and MariaDB 11.8.9 for a
    /// cancel during the read-only preamble).
    private func requireNotCancelled(_ owner: StatementTurn) throws {
        if isCancelled(owner) { throw DriverError.cancelled }
    }

    /// MySQL ends an EXPLAIN ANALYZE that is stopped, or that runs into
    /// `max_execution_time`, with the plan of what ran until then and nothing
    /// but a warning (verified against 8.4, 9.7 and 26.10), and the plan
    /// reads as if the statement had ended. Asked in the text protocol, since
    /// a prepared `SHOW WARNINGS` lists none.
    private func requireWholeRun(of owner: StatementTurn) async throws {
        try requireNotCancelled(owner)
        let interrupted = Int(MySQLProtocol.ErrorCode.QUERY_INTERRUPTED.rawValue)
        let warnings = try await connection.simpleQuery("SHOW WARNINGS").get()
        guard let warning = warnings.first(where: { $0.column("Code")?.int == interrupted }) else { return }
        try requireNotCancelled(owner)
        var fields = ServerErrorFields()
        fields.isStop = true
        throw DriverError.queryFailed(
            message: warning.column("Message")?.string ?? "Query execution was interrupted", code: Int32(interrupted), fields: fields
        )
    }

    private func isCancelled(_ owner: StatementTurn) -> Bool {
        owner.isCancelled || cancelBox.isCancelAsked(of: owner)
    }

    /// Streams the rows of `sql` into `writer` and returns the statement's
    /// statistics, leaving the stream open for the caller. The connection
    /// stops reading while the stream's reader is behind, so the duration of
    /// a large result includes the time its reader takes.
    /// The caller records the statement of `owner` as running before, so a
    /// cancel for it is sent, and as ended after.
    private func stream(
        _ statement: String,
        binds: [MySQLData] = [],
        zone: MySQLSessionZone?,
        owner: StatementTurn,
        clock: ContinuousClock,
        started: ContinuousClock.Instant,
        into writer: PacedWriter<Written>
    ) async throws -> QueryStats {
        let sql = comment + statement
        try await MySQLLongPackets.requireAccepted(sql, binds: binds, on: connection)
        StatementText.listener?(sql)
        await beforeStatement?(sql)
        let (loop, readGate) = (loop, readGate)
        // A Stop meant for the last statement may have opened the gate after
        // its end. Before the check, so that one for this statement comes
        // after the reset.
        loop.execute { readGate.reset() }
        try requireNotCancelled(owner)
        // The onRow callback runs sequentially on the connection's event loop →
        // the box needs no lock.
        let state = StreamState(writer: writer, zone: zone)
        if !binds.isEmpty, Self.isPlanRequest(sql) {
            return try await streamPlan(sql, binds: binds, owner: owner, state: state, clock: clock, started: started)
        }
        // Prepared, it lists none (see `requireWholeRun`).
        if binds.isEmpty, Self.listsWarnings(sql) { return try await streamViaTextProtocol(sql, state: state, clock: clock, started: started) }
        do {
            try await connection.query(
                sql,
                binds,
                onRow: { row in
                    guard state.add(row), !writer.hasRoom, readGate.shut() else { return }
                    writer.whenRoom { loop.execute { readGate.open() } }
                },
                onOK: { ok in
                    state.affectedRows = Int64(bitPattern: ok.affectedRows)
                }
            )
            // What the driver sends next, such as the COMMIT of a read-only
            // statement, must be answered however far the reader is.
            .always { _ in readGate.reset() }
            .get()
        } catch {
            // MySQL rejects CREATE FUNCTION/TRIGGER/PROCEDURE (and a few SHOW
            // forms) over the prepared-statement protocol (ER_UNSUPPORTED_PS,
            // 1295). Nothing has streamed yet, so retry once via the text
            // protocol, keeping every statement on the single SQL path.
            let untouched = !state.sentColumns && state.affectedRows == nil
            // The text protocol cannot carry binds, so a statement with binds
            // is not retried there: the error is the answer.
            if untouched, binds.isEmpty, Self.isUnsupportedPreparedStatement(error) {
                try requireNotCancelled(owner)
                textProtocolRetries += 1
                return try await streamViaTextProtocol(sql, state: state, clock: clock, started: started)
            }
            state.flush()
            throw error
        }
        state.flush()
        return QueryStats(
            rowsAffected: state.sentColumns ? nil : state.affectedRows,
            duration: clock.now - started
        )
    }

    private static func listsWarnings(_ sql: String) -> Bool {
        let lead = leadingWord(of: sql)
        return lead == "SHOW" && leadingWord(of: sql.drop(while: \.isWhitespace).dropFirst(lead.count)) == "WARNINGS"
    }

    /// Buffered text-protocol execution — the fallback when a statement can't be
    /// prepared. Small administrative statements only, so buffering is fine.
    private func streamViaTextProtocol(
        _ sql: String,
        state: StreamState,
        clock: ContinuousClock,
        started: ContinuousClock.Instant
    ) async throws -> QueryStats {
        for row in try await connection.simpleQuery(sql).get() { _ = state.add(row) }
        state.flush()
        return QueryStats(rowsAffected: state.sentColumns ? nil : 0, duration: clock.now - started)
    }

    /// Whether `sql` asks for a plan, also behind the settings that
    /// `PerStatementForm.setStatement` puts before it.
    static func isPlanRequest(_ sql: String) -> Bool {
        var text = sql[...]
        if text.hasPrefix("SET STATEMENT "), let end = text.range(of: " FOR ")?.upperBound { text = text[end...] }
        while true {
            text = text.drop(while: \.isWhitespace)
            // What the server reads in an executable comment is not known
            // here, and the way of a plan runs any statement.
            if text.hasPrefix("/*!") || text.hasPrefix("/*M!") { return true }
            let end: Substring.Index? = if text.hasPrefix("/*") {
                text.range(of: "*/")?.upperBound
            } else if text.hasPrefix("--") || text.hasPrefix("#") {
                text.firstIndex(where: \.isNewline)
            } else {
                nil
            }
            guard let end else { break }
            text = text[end...]
        }
        return ["EXPLAIN", "DESCRIBE", "DESC", "ANALYZE"].contains(leadingWord(of: text))
    }

    /// The plan of a statement with placeholders. The server prepares an
    /// `EXPLAIN` as a statement without columns and then answers with some.
    /// After placeholders the command of MySQLNIO 1.10.0 takes that answer
    /// for a row (observed on MySQL 8.4.13). `MySQLRowsCommand` reads it; this
    /// way does not depend on that.
    ///
    /// So the text and the values go into variables of the session, as bound
    /// values, and the server prepares the text from there
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-prepared-statements.html).
    ///
    /// The Performance Schema lists the EXECUTE by its name. One that measures
    /// runs the statement and has a name of its own, so the list of costly
    /// statements shows it (`ListedStatementText.isSystem`).
    private func streamPlan(
        _ sql: String, binds: [MySQLData], owner: StatementTurn, state: StreamState, clock: ContinuousClock,
        started: ContinuousClock.Instant
    ) async throws -> QueryStats {
        let values = binds.indices.map { "@berrydb_value_\($0 + 1)" }
        let variables = ["@berrydb_statement"] + values
        let connection = connection
        let isMeasured = sql.uppercased().contains("ANALYZE")
        let name = isMeasured ? "berrydb_measured" : "berrydb_plan"
        func forget() async {
            _ = try? await connection.simpleQuery("DEALLOCATE PREPARE \(name)").get()
            let empty = variables.map { $0 + " = NULL" }.joined(separator: ", ")
            _ = try? await connection.simpleQuery("SET " + empty).get()
        }
        do {
            let assignments = variables.map { $0 + " = ?" }.joined(separator: ", ")
            _ = try await connection.query("SET " + assignments, [MySQLData(string: sql)] + binds).get()
            _ = try await connection.simpleQuery("PREPARE \(name) FROM @berrydb_statement").get()
            try requireNotCancelled(owner)
            let stats = try await streamViaTextProtocol(
                "EXECUTE \(name) USING " + values.joined(separator: ", "), state: state, clock: clock, started: started
            )
            // Asked here, since `forget` empties the list of warnings.
            if isMeasured { try await requireWholeRun(of: owner) }
            await forget()
            return stats
        } catch {
            await forget()
            throw error
        }
    }

    /// Error 1295, ER_UNSUPPORTED_PS, which both servers word "This command
    /// is not supported in the prepared statement protocol yet" and MySQLNIO
    /// 1.9.1 delivers as `MySQLError.server` (verified against MySQL 8.4.11
    /// and MariaDB 11.8.9). The number decides, not the text: a syntax error
    /// quotes the statement, so `SELECT 1295 1295` fails with "near '1295'"
    /// and would be sent a second time.
    private static func isUnsupportedPreparedStatement(_ error: Error) -> Bool {
        guard case MySQLError.server(let packet) = error else { return false }
        return packet.errorCode == .UNSUPPORTED_PS
    }

 // MARK: - Value mapping

    /// Reads each cell by its position. MySQLNIO 1.9.1's
    /// `MySQLRow.column(_:table:)` returns the first column with a matching
    /// name and table, so two result columns that share a name, as in
    /// `SELECT 1 AS n, 2 AS n`, both read the first one's value (observed on
    /// MySQL 8.4.11 and MariaDB 11.8.9). The `MySQLData` is built as that
    /// method builds it, including the UNSIGNED flag, which decides how a
    /// binary-protocol integer is read.
    static func berryValues(from row: MySQLRow, zone: MySQLSessionZone? = nil) -> [BerryValue] {
        zip(row.columnDefinitions, row.values).map { definition, buffer in
            berryValue(
                from: MySQLData(
                    type: definition.columnType,
                    format: row.format,
                    buffer: buffer,
                    isUnsigned: definition.flags.contains(.COLUMN_UNSIGNED)
                ),
                definition: definition, zone: zone
            )
        }
    }

    /// `zone` is that of the session. Without it a `TIMESTAMP` is the time
    /// the server sent, and no moment.
    static func berryValue(
        from data: MySQLData, definition: MySQLProtocol.ColumnDefinition41, zone: MySQLSessionZone? = nil
    ) -> BerryValue {
        if data.buffer == nil { return .null }
        switch data.type {
        case .tiny, .short, .long, .int24, .longlong, .year:
            if let value = data.int { return .int(Int64(value)) }
            // `BIGINT UNSIGNED` goes on to 18446744073709551615.
            if let value = data.uint64 { return .decimal(String(value)) }
        case .bit:
            // The bytes of the number, the highest first, in both protocols.
            // MySQLNIO 1.9.1 reads one byte of them, or the digits they spell.
            if let bytes = data.buffer?.readableBytesView, bytes.count <= 8 {
                let number = bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                return Int64(exactly: number).map(BerryValue.int) ?? .decimal(String(number))
            }
        case .float, .double:
            if let value = data.double { return .double(value) }
        case .decimal, .newdecimal:
            if let value = data.string { return .decimal(value) }
            // Binary protocol ships DECIMAL as a length-encoded ASCII string,
            // but MySQLData.string does not cover NEWDECIMAL — read it raw.
            if var buffer = data.buffer,
               let value = buffer.readString(length: buffer.readableBytes) {
                return .decimal(value)
            }
        case .time:
            if let text = timeText(from: data) { return .text(text) }
        case .date:
            if let text = plainText(from: data) { return .text(text) }
            if let time = data.time {
                var components = DateComponents()
                components.year = time.year.map(Int.init)
                components.month = time.month.map(Int.init)
                components.day = time.day.map(Int.init)
                return .date(components)
            }
        case .datetime, .timestamp, .timestamp2, .datetime2:
            if let text = textThatIsNoDate(from: data) { return .text(text) }
            if let date = data.date {
                let isMoment = data.type == .timestamp || data.type == .timestamp2
                if isMoment, let zone { return .timestamp(zone.moment(of: date), hasTimezone: true) }
                return .timestamp(date, hasTimezone: false)
            }
        case .json:
            if let value = data.string { return .json(value) }
            // Same as DECIMAL: MySQLData.string does not cover MYSQL_TYPE_JSON.
            if var buffer = data.buffer,
               let value = buffer.readString(length: buffer.readableBytes) {
                return .json(value)
            }
        case .varchar, .varString, .string, .enum, .set,
             .tinyBlob, .mediumBlob, .longBlob, .blob, .geometry:
            // charset 63 (binary) → a real BLOB; everything else is a string.
            let isBinary = definition.characterSet == .binary
            if !isBinary, let value = data.string { return .text(value) }
            if var buffer = data.buffer,
               let bytes = buffer.readBytes(length: buffer.readableBytes) {
                return .bytes(Data(bytes))
            }
        case .null:
            return .null
        default:
            break
        }
        // Unrecognized / decode failure → keep the bytes (no data loss).
        if var buffer = data.buffer,
           let bytes = buffer.readBytes(length: buffer.readableBytes) {
            return .unknown(raw: Data(bytes), typeName: String(describing: data.type))
        }
        return .null
    }

    /// The text of a value that came in the text protocol.
    private static func plainText(from data: MySQLData) -> String? {
        guard data.format == .text, let buffer = data.buffer else { return nil }
        return buffer.getString(at: buffer.readerIndex, length: buffer.readableBytes)
    }

    /// A `TIME` runs from -838:59:59 to 838:59:59 and is no time of day
    /// (https://dev.mysql.com/doc/refman/8.4/en/time.html). The binary protocol
    /// sends the sign, the days, the hours, minutes and seconds, and the
    /// microseconds when there are any
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_binary_resultset.html).
    private static func timeText(from data: MySQLData) -> String? {
        if let text = plainText(from: data) { return text }
        guard var bytes = data.buffer else { return nil }
        if bytes.readableBytes == 0 { return "00:00:00" }
        guard let sign = bytes.readInteger(as: UInt8.self), let days = bytes.readInteger(endianness: .little, as: UInt32.self),
              let hours = bytes.readInteger(as: UInt8.self), let minutes = bytes.readInteger(as: UInt8.self),
              let seconds = bytes.readInteger(as: UInt8.self)
        else { return nil }
        let text = String(format: "%@%02d:%02d:%02d", sign == 1 ? "-" : "", Int(days) * 24 + Int(hours), Int(minutes), Int(seconds))
        guard let fraction = bytes.readInteger(endianness: .little, as: UInt32.self), fraction > 0 else { return text }
        return text + (fraction % 1000 == 0 ? String(format: ".%03d", fraction / 1000) : String(format: ".%06d", fraction))
    }

    /// The text, as the server writes it, of a `DATETIME` or `TIMESTAMP` that
    /// a `Date` made of it would change. One whose year, month or day is 0 is
    /// no day of a calendar. From 2^32 seconds on, before 1834 and after 2106,
    /// a `Date` does not keep the microseconds, and the last ones of the year
    /// 9999 become the year 10000. Before 1582 a formatter turns to the Julian
    /// calendar, days apart. A `TIMESTAMP` ends within 2^32 seconds.
    private static func textThatIsNoDate(from data: MySQLData) -> String? {
        let isTimestamp = data.type == .timestamp || data.type == .timestamp2
        func isKept(_ year: Int) -> Bool { isTimestamp || (1835...2105).contains(year) }
        if let text = plainText(from: data) {
            return yearOfMoment(text).map(isKept) == true ? nil : text
        }
        guard let time = data.time else { return nil }
        let (year, month, day) = (time.year ?? 0, time.month ?? 0, time.day ?? 0)
        guard year == 0 || month == 0 || day == 0 || !isKept(Int(year)) else { return nil }
        let clock = String(format: "%02d:%02d:%02d", time.hour ?? 0, time.minute ?? 0, time.second ?? 0)
        let fraction = time.microsecond.map { $0 > 0 ? String(format: ".%06d", $0) : "" } ?? ""
        return String(format: "%04d-%02d-%02d ", year, month, day) + clock + fraction
    }

    /// The year of `2024-01-31 23:59:59`, with up to six digits of a fraction,
    /// when every part is in its range, or nil. MySQLNIO 1.10.0 splits such a
    /// text and calculates with the seconds as they are (`MySQLTime.init(_:)`).
    private static func yearOfMoment(_ text: String) -> Int? {
        var text = text
        return text.withUTF8 { bytes in
            func number(_ range: Range<Int>) -> Int? {
                var number = 0
                for byte in bytes[range] {
                    guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
                    number = number * 10 + Int(byte - UInt8(ascii: "0"))
                }
                return number
            }
            guard bytes.count == 19 || (21...26).contains(bytes.count),
                  bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"), bytes[10] == UInt8(ascii: " "),
                  bytes[13] == UInt8(ascii: ":"), bytes[16] == UInt8(ascii: ":"),
                  bytes.count == 19 || (bytes[19] == UInt8(ascii: ".") && number(20..<bytes.count) != nil),
                  let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
                  let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
                  year > 0, BerryValue.daysSince1970(year: year, month: month, day: day) != nil,
                  hour < 24, minute < 60, second < 60
            else { return nil }
            return year
        }
    }

    /// Server errors that end a statement because it was stopped: 1317 ER_QUERY_INTERRUPTED, raised by KILL QUERY on
    /// both servers; 3024 ER_QUERY_TIMEOUT, MySQL's `MAX_EXECUTION_TIME`;
    /// 1969 ER_STATEMENT_TIMEOUT, MariaDB's `max_statement_time`. Verified
    /// against MySQL 8.4.11 and MariaDB 11.8.9, where MySQLNIO 1.9.1 delivers
    /// each as `MySQLError.server`. MySQL has no error 1969 and MariaDB lists
    /// 3024 as ER_UNUSED_1, so one list serves both.
    static let cancelErrorCodes: [MySQLProtocol.ErrorCode] = [.QUERY_INTERRUPTED] + timeLimitErrorCodes
    private static let timeLimitErrorCodes: [MySQLProtocol.ErrorCode] = [.QUERY_TIMEOUT, 1969]

    private static func isPastTimeLimit(_ error: any Error) -> Bool {
        guard case MySQLError.server(let packet) = error else { return false }
        return timeLimitErrorCodes.contains(packet.errorCode)
    }

    /// A cancel is decided by the server's error number. The text cannot
    /// decide it: a syntax error quotes the statement, so `SELECT 1317 1317`
    /// fails with "near '1317'", and a literal 'interrupted' reaches the
    /// message the same way.
    ///
    /// An error of `lostConnection(_:)` is a lost connection; every other one
    /// is a failed statement. So is one that was stopped while `isOwnStop` is
    /// false: nothing here can have stopped it, but a limit set on the server
    /// or a KILL by somebody else did.
    static func mapError(_ error: Error, isOwnStop: Bool = true) -> DriverError {
        if let driverError = error as? DriverError { return driverError }
        if isOwnStop, case MySQLError.server(let packet) = error, cancelErrorCodes.contains(packet.errorCode) {
            return .cancelled
        }
        if case MySQLError.server(let packet) = error, packet.errorCode == MySQLLongPackets.payloadTooLong {
            return .rowTooLong(limit: MySQLLongPackets.longestPayload)
        }
        if case MySQLError.protocolError = error { return .unreadableAnswer }
        if let detail = lostConnection(error) { return .connectionLost(detail) }
        // MySQLNIO keeps only the message of these two.
        let (number, state): (UInt16, String?) = switch error {
        case MySQLError.server(let packet): (packet.errorCode.rawValue, packet.sqlState)
        case MySQLError.duplicateEntry: (1062, "23000")
        case MySQLError.invalidSyntax: (1064, "42000")
        default: (0, nil)
        }
        let message = describe(error)
        guard number > 0 else { return .queryFailed(message: message, code: nil) }
        var fields = ServerErrorFields()
        fields.sqlState = state
        // 1205 is a wait for a lock past `innodb_lock_wait_timeout`.
        fields.isStop = cancelErrorCodes.contains { $0.rawValue == number } || number == 1205
        fields.isRefusal = refusals.contains(number)
        fields.place = place(of: number, in: message)
        return .queryFailed(message: message, code: Int32(number), fields: fields)
    }

    /// Access denied to a database (1044), a table (1142), a column (1143),
    /// for want of a global privilege (1227) and to a routine (1370)
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html).
    private static let refusals: Set<UInt16> = [1044, 1142, 1143, 1227, 1370]

    /// Both servers name the rest of the text and its line for a syntax error
    /// (1064), and the column (1054) or the table (1146) that does not exist,
    /// in single quotes in every language.
    private static func place(of number: UInt16, in message: String) -> ErrorPlace? {
        guard let open = message.firstIndex(of: "'") else { return nil }
        let quoted = message[message.index(after: open)...]
        switch number {
        case 1064:
            // The text can hold quotes of its own.
            guard let close = quoted.lastIndex(of: "'"),
                  let line = quoted[close...].split(whereSeparator: { !$0.isNumber }).last.flatMap({ Int($0) }) else { return nil }
            return .rest(String(quoted[..<close]), line: line)
        case 1054, 1146:
            return quoted.firstIndex(of: "'").map { .name(String(quoted[..<$0])) }
        default:
            return nil
        }
    }

    /// What to say of the lost connection a statement failed with; nil when
    /// `error` does not mean the connection is gone.
    ///
    /// `MySQLError.closed`: MySQLNIO 1.9.1 raises it for a statement sent on
    /// a connection whose channel is no longer active, and for each
    /// statement still queued when the channel goes
    /// (`MySQLConnection.send`, `MySQLConnectionHandler.channelInactive`).
    /// Verified against MySQL 8.4.11 and MariaDB 11.8.9: after `KILL` of the
    /// connection from another session, every later statement, a read-only
    /// one and the read-only setup included, failed with it.
    ///
    /// The other errors come from the layers below. MySQLNIO 1.10.0 fails
    /// the running statement with whatever error reaches
    /// `MySQLConnectionHandler.errorCaught`, before it sees the channel
    /// close. Listed are the ones swift-nio 2.106.1 and swift-nio-ssl 2.37.2
    /// raise only together with closing the channel:
    /// - `uncleanShutdown`, for a TLS connection that ends without a
    ///   close_notify alert (`NIOSSLHandler.channelInactive`), which is how
    ///   MySQL 8.4.13 and MariaDB 11.8.10 end a session on `KILL`;
    /// - `shutdownFailed`, `readInInvalidTLSState` and `BoringSSLError`, for
    ///   a TLS session that can no longer be read or shut down
    ///   (`NIOSSLHandler.doShutdownStep`, `channelRead`, `doDecodeData`);
    /// - `IOError`, for a socket read that failed, such as on a reset, with
    ///   or without TLS (`BaseSocketChannel.readable0`);
    /// - `ioOnClosedChannel`, for a statement written just after the channel
    ///   closed and its handlers were removed (`ChannelPipeline._write0`).
    private static func lostConnection(_ error: Error) -> String? {
        switch error {
        case MySQLError.closed, NIOSSLError.uncleanShutdown, ChannelError.ioOnClosedChannel:
            "MySQL connection closed"
        case NIOSSLError.shutdownFailed, NIOSSLError.readInInvalidTLSState, is BoringSSLError, is IOError:
            "MySQL connection closed: \(String(describing: error))"
        default:
            nil
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error as? MySQLError {
        case .server(let packet)?: return packet.errorMessage
        case .duplicateEntry(let message)?, .invalidSyntax(let message)?: return message
        case let error?: return String(reflecting: error)
        case nil: break
        }
        // Their localizedDescription is only "NIOSSLExtraError error 1";
        // the description names the failure and the host name checked.
        if error is NIOSSLExtraError || error is NIOSSLError {
            return String(describing: error)
        }
        return error.localizedDescription
    }

    // MARK: - Control

    /// Cancels the statement that holds the connection's turn, if one
    /// runs. A statement sent without the turn, by `queryAll(_:)`, `ping()`
    /// or the introspector, is not one the caller can mean.
    public nonisolated func cancelCurrentQuery() {
        guard let target = cancelBox.startCancel() else { return }
        // The stream goes on until the server answers the cancel, and its
        // reader may take nothing until then.
        loop.execute { [readGate] in readGate.stayOpen() }
        sendCancel(to: target)
    }

    /// Cancels the statement of the stream whose turn is `owner`, if that
    /// statement is the one running.
    private nonisolated func cancelStatement(of owner: StatementTurn) {
        guard let target = cancelBox.startCancel(of: owner) else { return }
        sendCancel(to: target)
    }

    /// How long a cancel waits before it asks the server again.
    private static let cancelInterval: UInt64 = 200_000_000

    /// How long a cancel waits before it makes its connection again. Longer
    /// than `cancelInterval`: each try is a whole login, and the usual
    /// refusal comes from a server that is at its connection limit.
    private static let cancelConnectInterval: UInt64 = 1_000_000_000

    /// Sends `KILL QUERY` on a second connection until the statement ends.
    /// `KILL QUERY <connection id>` ends whatever the connection runs
    /// when the server reads it, and MySQL has no form that names the
    /// statement (https://dev.mysql.com/doc/refman/8.4/en/kill.html).
    /// MariaDB's `KILL QUERY ID <query id>` does
    /// (https://mariadb.com/kb/en/kill/), but the connection-ID form is the
    /// one both servers share. Opening the second connection takes
    /// several round trips, and in that time the statement can end and the
    /// next one start. So each KILL goes out only when the server does not
    /// list the connection as idle and this connection still records the
    /// same statement as its own. The text the
    /// server lists is not compared with the statement sent: for a CALL it
    /// is the innermost statement the procedure runs
    /// (https://dev.mysql.com/doc/refman/8.4/en/show-processlist.html), so
    /// Stop would never end a procedure. A read of the process list that
    /// fails, as on a server or proxy that hides it, sends the KILL anyway.
    ///
    /// One KILL is not enough. `MySQLRowsCommand` sends each statement as a
    /// COM_STMT_PREPARE and, once that is answered, a COM_STMT_EXECUTE.
    /// Between the two the server runs nothing and
    /// lists the connection as idle (verified against MySQL 8.4.13, where a
    /// cancel that asked once let the statement run on). During the prepare
    /// the list already shows the text; whether a KILL sent then is noticed
    /// is up to the server. So the cancel asks again until the statement
    /// ends, the connection closes, the second connection is lost or
    /// `cancelLimit` passes.
    ///
    /// The second connection can be refused, as by a server at
    /// max_connections (error 1040,
    /// https://dev.mysql.com/doc/refman/8.4/en/too-many-connections.html),
    /// which accepts it once another session ends. A cancel given up there
    /// would leave the statement running with nothing shown, so the
    /// connection is made again within the same bounds. Only a failure that
    /// can pass by itself is tried again (`passesByItself(_:)`).
    ///
    /// A statement sent without the connection's turn, such as a catalog
    /// read, may wait behind the cancelled one in MySQLNIO's queue. A KILL
    /// that is on its way when the cancelled one ends can reach it instead.
    private nonisolated func sendCancel(to target: (connectionID: UInt64, owner: StatementTurn)) {
        let cancelBox = cancelBox
        Task {
            let deadline = ContinuousClock.now + cancelBox.cancelLimit
            var made: MySQLConnection?
            while made == nil, cancelBox.isRunning(target.owner), ContinuousClock.now < deadline {
                let left = deadline - ContinuousClock.now
                do {
                    made = try await Self.makeRawConnection(
                        cancelBox.config, within: min(Self.connectTimeout, left), asCause: true)
                } catch {
                    guard Self.passesByItself(error) else { break }
                    cancelBox.cancelConnection(refused: true)
                    // Not past the limit: a Stop pressed after it starts a
                    // cancel of its own, which this one would swallow.
                    let (seconds, attoseconds) = (deadline - ContinuousClock.now).components
                    let untilLimit = max(0, seconds * 1_000_000_000 + attoseconds / 1_000_000_000)
                    try? await Task.sleep(nanoseconds: min(Self.cancelConnectInterval, UInt64(untilLimit)))
                }
            }
            cancelBox.cancelConnection(refused: false)
            guard let companion = made else {
                cancelBox.cancelFinished(for: target.owner)
                return
            }
            while cancelBox.isRunning(target.owner), !companion.isClosed, ContinuousClock.now < deadline {
                if await Self.runsAStatement(target.connectionID, on: companion), cancelBox.startKill(for: target.owner) {
                    _ = try? await Self.ask(Self.killQuery(connectionID: target.connectionID), on: companion)
                    cancelBox.killAnswered()
                }
                try? await Task.sleep(nanoseconds: Self.cancelInterval)
            }
            // Before the close, which can wait for the server, so that Stop
            // pressed from here on starts another cancel.
            cancelBox.cancelFinished(for: target.owner)
            try? await companion.close().get()
        }
    }

    /// The answer to `sql` on a cancel's second connection. A server silent
    /// for as long as a connect may take counts as gone, and the connection
    /// closes, which fails the statement: nothing else bounds the wait, and
    /// `MySQLCancelBox.ended(by:)` waits for the answer to a KILL.
    private static func ask(_ sql: String, on companion: MySQLConnection) async throws -> [MySQLRow] {
        let channel = companion.channel
        let silence = channel.eventLoop.scheduleTask(in: .seconds(connectTimeout.components.seconds)) {
            channel.close(promise: nil)
        }
        defer { silence.cancel() }
        return try await companion.simpleQuery(sql).get()
    }

    /// False only when the server lists `connectionID` as running nothing;
    /// true when the list cannot be read.
    private static func runsAStatement(_ connectionID: UInt64, on companion: MySQLConnection) async -> Bool {
        do {
            let rows = try await ask(runningStatementQuery(connectionID: connectionID), on: companion)
            return runsAStatement(listed: rows.first.map { berryValues(from: $0) })
        } catch {
            return true
        }
    }

    /// `row` is the connection's row of the process list; its INFO is NULL
    /// while the connection runs nothing. A missing row does not stop the
    /// KILL: on the server itself a KILL for a connection that is gone only
    /// fails, and behind a proxy the ID the driver read may not be listed
    /// while the statement runs.
    static func runsAStatement(listed row: [BerryValue]?) -> Bool {
        row?.first != .null
    }

    /// The running statement's first characters for `connectionID`, as
    /// many as tell NULL from a statement without sending back a statement
    /// of several megabytes. A user without the PROCESS privilege still
    /// sees the threads of its own account
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-processlist-table.html),
    /// and the second connection logs in as the same account. MySQL and
    /// MariaDB both have this table, and the live cancel test in
    /// `MySQLErrorMappingTests` finds a running statement in it.
    static func runningStatementQuery(connectionID: UInt64) -> String {
        "SELECT LEFT(INFO, 1) FROM information_schema.PROCESSLIST WHERE ID = \(connectionID)"
    }

    static func killQuery(connectionID: UInt64) -> String {
        "KILL QUERY \(connectionID)"
    }

    /// MySQL switches databases with USE — text protocol (statement cannot be prepared).
    public func setDatabase(_ name: String) async throws {
        let quoted = MySQLDialect().quoteIdentifier(name)
        // Not between a bound statement and the check before it.
        await turn.take()
        defer { turn.give() }
        do {
            current = .unknown
            _ = try await connection.simpleQuery("USE \(quoted)").get()
        } catch {
            throw Self.mapError(error)
        }
        _ = await databaseOfLastStatement()
    }

    public nonisolated var introspector: any Introspector {
        MySQLIntrospector(connection: self)
    }

    // MARK: - DatabaseSwitching

    public nonisolated var objectNamesCarryDatabase: Bool { true }

    public func currentDatabase() async throws -> String? {
        guard case .text(let name)? = try await queryAll("SELECT DATABASE()").first?.first else { return nil }
        return name
    }

    // MARK: - CurrentDatabaseAnnouncing

    public nonisolated var announcedDatabase: String? {
        guard case .known(let name) = announced.withLock({ $0 }) else { return nil }
        return name
    }

    public nonisolated var hasNoDatabase: Bool {
        guard case .known(nil) = announced.withLock({ $0 }) else { return false }
        return true
    }

    private func announce() {
        let now: CurrentDatabase = isClosed ? .unknown : current
        announced.withLock { $0 = now }
    }

    /// Every read names its database, so none depends on the current one.
    public nonisolated func introspector(in database: String) -> any Introspector {
        MySQLIntrospector(connection: self, defaultDatabase: database)
    }

    /// Database names are compared without case when
    /// `lower_case_table_names` is not 0
    /// (https://dev.mysql.com/doc/refman/8.4/en/identifier-case-sensitivity.html),
    /// and `DATABASE()` can then differ in case from the catalog's name.
    public func isSameDatabase(_ name: String, _ other: String) async -> Bool {
        if name == other { return true }
        guard name.caseInsensitiveCompare(other) == .orderedSame else { return false }
        if let ignoresDatabaseCase { return ignoresDatabaseCase }
        guard case .int(let setting)? = try? await queryAll("SELECT @@lower_case_table_names").first?.first else {
            return false
        }
        ignoresDatabaseCase = setting != 0
        return setting != 0
    }

    private func requireDatabase(_ database: String) async throws {
        let name = try await databaseAndZone()
        if let name, await isSameDatabase(name, database) { return }
        throw DriverError.databaseChanged(expected: database, current: name)
    }

    /// First words of statements that leave the current database as it is.
    /// After any other one, USE and DROP DATABASE among them, it is read
    /// again when a result needs it.
    private static let keepsDatabase: Set<String> = [
        "SELECT", "WITH", "TABLE", "SHOW", "EXPLAIN", "INSERT", "UPDATE", "DELETE", "REPLACE",
        "START", "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE", "ALTER",
        "TRUNCATE", "DESCRIBE", "DESC", "ANALYZE",
    ]
    /// The same for statements that only their second word tells. The others
    /// that begin so can change it: `DROP DATABASE`, MariaDB's
    /// `BEGIN NOT ATOMIC`, which can hold one, and its
    /// `SET STATEMENT ... FOR`, which runs another statement
    /// (https://mariadb.com/docs/server/reference/sql-statements/administrative-sql-statements/set-commands/set-statement).
    private static let keepsDatabaseBefore: [String: Set<String>] = [
        "BEGIN": ["WORK"], "DROP": ["TABLE", "TEMPORARY", "VIEW", "INDEX", "TRIGGER", "PROCEDURE", "FUNCTION"],
        "SET": ["NAMES", "AUTOCOMMIT"],
    ]
    /// First words of statements whose rows can be edited, and the empty
    /// word of a text that starts with something else, such as a comment.
    private static let reads: Set<String> = ["SELECT", "WITH", "TABLE", ""]

    private static func leadingWord(of sql: some StringProtocol) -> String {
        sql.drop(while: \.isWhitespace).prefix(while: \.isLetter).uppercased()
    }

    static func mayChangeDatabase(_ sql: String) -> Bool {
        let lead = leadingWord(of: sql)
        guard !keepsDatabase.contains(lead) else { return false }
        let rest = sql.drop(while: \.isWhitespace).dropFirst(lead.count)
        if lead == "BEGIN", rest.allSatisfy({ $0.isWhitespace || $0 == ";" }) { return false }
        let second = leadingWord(of: rest)
        // MariaDB's CREATE OR REPLACE DATABASE drops the database first
        // (https://mariadb.com/docs/server/reference/sql-statements/data-definition/create/create-database).
        if lead == "CREATE" { return second.isEmpty || second == "OR" }
        return keepsDatabaseBefore[lead]?.contains(second) != true
    }

    /// For a statement that did not change it. Nil when it cannot be read.
    private func databaseOfLastStatement() async -> String? {
        if case .known(let name) = current { return name }
        guard let name = try? await databaseAndZone() else { return nil }
        current = .known(name)
        return name
    }

    public func ping() async -> Bool {
        guard !isClosed else { return false }
        do {
            _ = try await connection.simpleQuery("SELECT 1").get()
            return true
        } catch {
            return false
        }
    }

    /// How long a close waits for the statement a cancel is ending: as long
    /// as swift-nio-ssl 2.37.2 waits by default for the server's answer to
    /// its own close (`TLSConfiguration.shutdownTimeout`), which a server
    /// that runs a statement does not give.
    private static let closeWaitsForCancel = Duration.seconds(5)

    /// A disconnect stops the running statement and closes at once. Without
    /// the wait the server would run that statement on, since it does not
    /// look at the connection meanwhile. The KILL cannot go out after the
    /// close has begun: over TLS, MySQLNIO 1.10.0 stops the process when a
    /// prepared statement ends while the channel closes. Its COM_STMT_CLOSE
    /// can no longer be written, `MySQLConnectionHandler.errorCaught` takes
    /// the statement off the queue, and `handleCommandState` takes it off
    /// once more (observed with MySQL 8.4.13).
    ///
    /// A result that waits for its reader is cancelled here for the same
    /// reason: the rows already sent would be read during the close and end
    /// the statement then.
    public func close() async {
        await close(waitingForCancel: Self.closeWaitsForCancel)
    }

    /// `limit` is a parameter so a test can give a loaded machine more time.
    func close(waitingForCancel limit: Duration) async {
        guard !isClosed else { return }
        isClosed = true
        announce()
        if await (try? loop.submit({ [readGate] in readGate.hasShut }).get()) ?? false { cancelCurrentQuery() }
        await cancelBox.cancelSettled(within: limit)
        cancelBox.markClosed()
        // A server's answer to the close comes after the rows it has sent.
        loop.execute { [readGate] in readGate.stayOpen() }
        try? await connection.close().get()
    }

    // MARK: - Internal query for introspection (text protocol, small results)

    func queryAll(_ sql: String) async throws -> [[BerryValue]] {
        try await textQuery(bounded(sql))
    }

    /// `sql` with `GROUP_CONCAT` results allowed up to `groupConcatMaxLength`
    /// characters. Set for the statement alone where the server can, so the
    /// session keeps its own limit and a pooled server session never carries
    /// it to another client; otherwise set for the session first.
    func queryAll(_ sql: String, groupConcatMaxLength: Int) async throws -> [[BerryValue]] {
        let form = await serverForm()
        guard form != .none else {
            _ = try await queryAll("SET SESSION group_concat_max_len = \(groupConcatMaxLength)")
            return try await queryAll(sql)
        }
        return try await textQuery(
            Self.statement(sql, form: form, timeout: statementTimeout, groupConcatMaxLength: groupConcatMaxLength)
        )
    }

    /// The row of a SHOW CREATE, and what the `sql_mode` of the session hid
    /// from it. Such a mode leaves out AUTO_INCREMENT or the engine without a
    /// word (`HidingModes`), and ANSI_QUOTES puts names in quotes that a
    /// session without it takes for a text. Where the server can set a mode
    /// for a statement, the row is read in none then. The session keeps its
    /// own.
    ///
    /// Only then: ProxySQL does not know SET STATEMENT and binds the session
    /// to one group of servers from there on
    /// (https://proxysql.com/documentation/global-variables/mysql-variables/#mysql-set_query_lock_on_hostgroup).
    /// A server behind a proxy can also have another version than the proxy
    /// says, so a statement that fails with the setting is sent without it.
    ///
    /// It takes the connection's turn, so no `SET` of the user runs between
    /// the question for the mode and the definition.
    func showCreate(_ sql: String) async throws -> (row: [BerryValue]?, hiding: HidingModes, laterMode: String) {
        let form = await serverForm()
        await turn.take()
        defer { turn.give() }
        let mode = try await currentMode()
        var hiding = HidingModes(mode, hidesColumnsInANSI: true)
        if form == .setStatement, !hiding.ofTables.isEmpty || hiding.quotesNamesAsANSI {
            let neutral = Self.statement(
                sql, form: form, timeout: statementTimeout, groupConcatMaxLength: nil, withoutMode: true
            )
            do {
                return (try await textQuery(neutral).first, HidingModes("", hidesColumnsInANSI: true), givenMode ?? mode)
            } catch DriverError.queryFailed {}
        }
        if hiding.ofColumns == ["ANSI"], await writesColumnsInANSI() { hiding = HidingModes(mode, hidesColumnsInANSI: false) }
        return (try await queryAll(sql).first, hiding, givenMode ?? mode)
    }

    /// Whether SHOW CREATE has all of a column in the mode ANSI. Not asked of
    /// `VERSION()`, which an administrator or a proxy can set: a server runs
    /// what stands in a comment for its own release or an earlier one, and
    /// only MariaDB runs `/*M!`
    /// (https://mariadb.com/kb/en/comment-syntax/,
    /// https://dev.mysql.com/doc/refman/8.4/en/comments.html). MariaDB
    /// before 11.7.1 and MySQL answer 3. Any other answer, as from a proxy
    /// that takes comments away, is no yes.
    private func writesColumnsInANSI() async -> Bool {
        if let knownToWriteColumns { return knownToWriteColumns }
        let sum = try? await textQuery("SELECT 1 /*!50000 + 2 */ /*M!110701 + 4 */").first?.first?.displayString
        guard let sum else { return false }
        knownToWriteColumns = sum == "3"
        return sum == "3"
    }

    /// The `sql_mode` in which a statement made of a definition will run: that
    /// of this session, or on a connection of the app's own the one that the
    /// server gives a session.
    func laterMode() async throws -> String {
        if let givenMode { return givenMode }
        await turn.take()
        defer { turn.give() }
        return try await currentMode()
    }

    /// Read once for all definitions that are read in a row. The caller has
    /// the turn.
    private func currentMode() async throws -> String {
        if let sessionMode { return sessionMode }
        let mode = try await queryAll("SELECT @@SESSION.sql_mode").first?.text(0) ?? ""
        sessionMode = mode
        return mode
    }

    /// MySQL has no `sql_mode` for a SHOW alone, so the session is given one
    /// that hides nothing. It keeps every other mode it began with.
    public func readDefinitionsWhole() async {
        await turn.take()
        defer { turn.give() }
        guard let mode = try? await currentMode() else { return }
        let whole = HidingModes.takenOut(of: mode)
        guard whole != mode.uppercased() else { return }
        givenMode = mode
        sessionMode = nil
        _ = try? await queryAll("SET SESSION sql_mode = '\(whole)'")
    }

    private func textQuery(_ statement: String) async throws -> [[BerryValue]] {
        guard !isClosed else { throw DriverError.notConnected }
        let sql = comment + statement
        do {
            try await MySQLLongPackets.requireAccepted(sql, on: connection)
            StatementText.listener?(sql)
            let rows = try await connection.simpleQuery(sql).get()
            return rows.map { Self.berryValues(from: $0) }
        } catch {
            throw mapped(error)
        }
    }

    /// The columns of `statement` with where they come from. It is prepared
    /// and never run.
    func describe(_ statement: String) async throws -> [MySQLProtocol.ColumnDefinition41] {
        guard !isClosed else { throw DriverError.notConnected }
        let sql = comment + statement
        do {
            try await MySQLLongPackets.requireAccepted(sql, on: connection)
            StatementText.listener?(sql)
            return try await connection.describe(sql).get()
        } catch {
            throw mapped(error)
        }
    }

    /// Interrupted, a statement may have met the KILL sent for the one before
    /// it (`sendCancel(to:)`).
    private func mapped(_ error: any Error) -> DriverError {
        Self.mapError(error, isOwnStop: isLimitedByApp || Task.isCancelled || !Self.isPastTimeLimit(error))
    }

    // MARK: - Asking for the transaction state

    /// Releases a savepoint it has just set, which fails outside a
    /// transaction, where the server forgets a savepoint at once (checked on
    /// servers by `MySQLTransactionScopeTests`). MariaDB's `@@in_transaction`
    /// (https://mariadb.com/kb/en/server-system-variables/#in_transaction)
    /// would answer in one statement, but MySQL has no such variable.
    ///
    /// It takes the connection's turn, so no other statement of `execute(_:)`
    /// runs between the two. Like any statement that is not a diagnostic
    /// one, it clears what `SHOW WARNINGS` lists for the one before it
    /// (https://dev.mysql.com/doc/refman/8.4/en/show-warnings.html).
    public func probeTransactionState() async -> ServerTransactionState {
        guard !isClosed else { return .unknown }
        await turn.take()
        defer { turn.give() }
        do {
            _ = try await connection.simpleQuery("SAVEPOINT berrydb_state").get()
        } catch {
            return .unknown
        }
        do {
            _ = try await connection.simpleQuery("RELEASE SAVEPOINT berrydb_state").get()
            return .open
        } catch MySQLError.server(let packet) where packet.errorCode == .SP_DOES_NOT_EXIST {
            return .none
        } catch {
            return .unknown
        }
    }

    // MARK: - Settings for one statement

    /// The process list has no column for a client's name, so the statements
    /// of a side connection carry it in a comment. It is added to the text as
    /// it is sent, behind every look at how a statement starts, and holds no
    /// line break, so the line an error names stays the same. The connection
    /// the user's statements run on adds nothing. Only plain characters of
    /// the name are kept: `*/` would end the comment, and one that begins
    /// with `!` is run (https://dev.mysql.com/doc/refman/8.4/en/comments.html).
    static func comment(for config: ConnectionConfig) -> String {
        guard let name = config.applicationName, name != ConnectionConfig.mainApplicationName else { return "" }
        let plain = name.filter { $0.isASCII && ($0.isLetter || $0.isNumber || " ()-".contains($0)) }
        return "/* \(plain) */ "
    }

    /// How a server sets a variable for one statement.
    enum PerStatementForm: Equatable {
        /// MySQL 8.0.3 and later: `MAX_EXECUTION_TIME` and `SET_VAR` optimizer
        /// hints after `SELECT`
        /// (https://dev.mysql.com/doc/refman/8.4/en/optimizer-hints.html#optimizer-hints-execution-time,
        /// https://dev.mysql.com/doc/refman/8.4/en/optimizer-hints.html#optimizer-hints-set-var).
        /// Hints apply to `SELECT` only, so a `SHOW` statement runs as it is.
        case optimizerHints
        /// MariaDB 10.1.2 and later: `SET STATEMENT ... FOR`
        /// (https://mariadb.com/kb/en/set-statement/). MariaDB reads MySQL's
        /// hints as plain comments.
        case setStatement
        /// An older server, or a version that could not be read: a setting
        /// can only be made for the session.
        case none
    }

    /// Bounds every later statement by `timeout` on its own, leaving nothing
    /// on the server session, where the server offers a per-statement form.
    /// Verified against MySQL 8.4.11 (mysql:8.4), where the hint interrupts a
    /// `SELECT` with error 3024, and MariaDB 11.8.9 (mariadb:11), where
    /// `SET STATEMENT max_statement_time` interrupts it with error 1969; on
    /// both the session's own setting reads 0 afterwards.
    public func boundEachStatement(by timeout: Duration) async -> Bool {
        isLimitedByApp = true
        guard await serverForm() != .none else { return false }
        statementTimeout = timeout
        return true
    }

    private func bounded(_ sql: String) -> String {
        guard let statementTimeout, let perStatementForm else { return sql }
        return Self.statement(sql, form: perStatementForm, timeout: statementTimeout, groupConcatMaxLength: nil)
    }

    private func serverForm() async -> PerStatementForm {
        if let perStatementForm { return perStatementForm }
        let version: String? = if case .text(let text)? = try? await textQuery("SELECT VERSION()").first?.first {
            text
        } else {
            nil
        }
        let form = MySQLVersion(version).perStatementForm
        perStatementForm = form
        return form
    }

    /// `sql` with the given settings for itself alone, or as it is when it is
    /// not a statement the form applies to. `withoutMode` is for a SHOW, which
    /// MySQL has no form for.
    static func statement(
        _ sql: String, form: PerStatementForm, timeout: Duration?, groupConcatMaxLength: Int?, withoutMode: Bool = false
    ) -> String {
        let trimmed = sql.drop { $0.isWhitespace }
        let keyword = trimmed.prefix { $0.isLetter }.uppercased()
        let seconds = timeout.map { Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18 }
        switch form {
        case .optimizerHints:
            // The hint ends the plan of a SELECT as well, measured or not:
            // the server can run a subquery to plan around it (observed on
            // MySQL 8.4.13, 9.7.4 and 26.10.0).
            let head = trimmed.prefix(27).uppercased()
            guard let lead = [
                "SELECT", "EXPLAIN SELECT", "EXPLAIN FORMAT=JSON SELECT", "EXPLAIN ANALYZE SELECT",
            ].first(where: {
                head.hasPrefix($0) && head.dropFirst($0.count).first?.isLetter != true
            }) else { return sql }
            let rest = trimmed.dropFirst(lead.count), own = rest.drop { $0.isWhitespace }
            let ownHints = own.hasPrefix("/*+") ? own.dropFirst(3) : ""
            var hints: [String] = []
            // The server takes the first of two limits.
            if let limit = seconds.map({ Int(($0 * 1_000).rounded()) }), limit < Self.timeLimit(in: ownHints) ?? .max {
                hints.append("MAX_EXECUTION_TIME(\(limit))")
            }
            if let groupConcatMaxLength { hints.append("SET_VAR(group_concat_max_len = \(groupConcatMaxLength))") }
            guard !hints.isEmpty else { return sql }
            // MySQL 8.4.11 ignored the hints of a second comment without a
            // warning, so every hint goes in one, those of the statement too:
            // without them the plan could be another one.
            let comment = "\(lead) /*+ \(hints.joined(separator: " "))"
            return ownHints.isEmpty ? comment + " */" + rest : comment + " " + ownHints
        case .setStatement:
            guard ["SELECT", "SHOW", "EXPLAIN"].contains(keyword) else { return sql }
            var settings: [String] = []
            if let seconds { settings.append("max_statement_time=\(String(format: "%g", seconds))") }
            if let groupConcatMaxLength { settings.append("group_concat_max_len=\(groupConcatMaxLength)") }
            // A number, since '' is NULL in the mode EMPTY_STRING_IS_NULL
            // (https://mariadb.com/kb/en/sql-mode/).
            if withoutMode { settings.append("sql_mode=0") }
            guard !settings.isEmpty else { return sql }
            return "SET STATEMENT \(settings.joined(separator: ", ")) FOR " + trimmed
        case .none:
            return sql
        }
    }

    /// The limit in milliseconds that the hints at the start of `text` set;
    /// nil without one. Zero sets none.
    private static func timeLimit(in text: Substring) -> Int? {
        let hints = text.range(of: "*/").map { text[..<$0.lowerBound] } ?? text
        let limit = hints.range(of: #"\bMAX_EXECUTION_TIME\s*\(\s*\d+"#, options: [.regularExpression, .caseInsensitive])
        return limit.flatMap { Int(hints[$0].filter(\.isNumber)) }.flatMap { $0 > 0 ? $0 : nil }
    }
}

// MARK: - Read-only statements

/// Each statement runs in a transaction of its own started with START
/// TRANSACTION READ ONLY, where the server refuses a change to a table with
/// error 1792 (https://dev.mysql.com/doc/refman/8.4/en/commit.html,
/// https://mariadb.com/kb/en/start-transaction/). A transaction per statement
/// rather than a read-only session alone, because a statement may switch the
/// session's default back to READ WRITE; the switch then reaches no later
/// statement, which sets the default again and starts its own read-only
/// transaction.
///
/// Some statements leave the read-only transaction before they write, so a
/// text runs only when it starts like a read (`ReadOnlyAllowlist.mysql`) and
/// holds no executable comment. Verified against MariaDB 11.8.9, each from
/// inside START TRANSACTION READ ONLY in a read-only session:
/// `SET STATEMENT transaction_read_only=0 FOR DROP TABLE t` drops the table
/// (https://mariadb.com/kb/en/set-statement/), and a compound statement
/// (https://mariadb.com/kb/en/begin-end/) such as `BEGIN NOT ATOMIC COMMIT;
/// SET SESSION TRANSACTION READ WRITE; INSERT …; END` writes; on MySQL 8.4.11
/// and MariaDB a CALL of a procedure that does the same writes too.
///
/// `SELECT … INTO OUTFILE` writes a file on the server from inside a
/// read-only transaction
/// (https://dev.mysql.com/doc/refman/8.4/en/select-into.html). The approval
/// classifier sends any statement with INTO to the card; what stops the file
/// is a database account without the FILE privilege.
///
/// `ping()`, `queryAll(_:)` and the introspector do not take the
/// connection's turn, so a connection prepared with
/// `prepareReadOnly()` runs its statements through
/// `executeReadOnly(_:timeout:)` or `executeReadOnly(_:parameters:timeout:)`
/// only: a statement sent another way while a read-only transaction is open
/// runs inside it, and its own COMMIT would end that transaction.
extension MySQLDriverConnection: ReadOnlyExecuting, ValueFormDeciding {
    /// Seconds a statement waits for a metadata lock, such as one held by an
    /// uncommitted ALTER of the user's, before it fails
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_lock_wait_timeout).
    static let readOnlyLockWaitSeconds = 5

    /// What runs before each read-only statement, through the text protocol.
    /// A statement that causes an implicit commit, such as CREATE or DROP
    /// TABLE, ends the read-only transaction before it runs
    /// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html) and
    /// then runs under the session's default access mode, so the session is
    /// made read-only again before every statement, in case the statement
    /// before it switched it back; a stored function a SELECT calls can.
    /// Verified against MySQL 8.4.11 and MariaDB 11.8.9: in a read-write
    /// session DROP TABLE runs from inside START TRANSACTION READ ONLY, and
    /// in a read-only session it fails with error 1792. The allowlist keeps
    /// such statements off this connection; the session's mode is the second
    /// line.
    static let readOnlyPreamble = [
        "SET SESSION TRANSACTION READ ONLY",
        "START TRANSACTION READ ONLY",
    ]

    /// Sets the lock wait and reads it back, checks that the read-only
    /// preamble is accepted, and checks that the connection refuses two
    /// statements sent as one. MySQLNIO 1.9.1 does not ask for
    /// CLIENT_MULTI_STATEMENTS (`CapabilityFlags.clientDefault`); if a server
    /// ran a second statement anyway, that statement would not be bound by
    /// the transaction this path opens around the first. The access mode of
    /// a transaction has no variable to read back: `transaction_read_only`
    /// holds the session's default
    /// (https://dev.mysql.com/doc/refman/8.4/en/set-transaction.html).
    ///
    /// The session's SQL mode and client character set are read with the
    /// lock wait, for the placeholder count (`MySQLPlaceholders.Session`),
    /// and hold for every statement after it: the connection then runs only
    /// statements that start like a read, a SELECT cannot assign a system
    /// variable, and a stored function's `SET SESSION sql_mode` or
    /// `SET character_set_client` is gone once it returns (verified against
    /// MySQL 8.4.11 and MariaDB 11.8.9). A SET_VAR hint does not change how
    /// its own statement is read (verified against MySQL 8.4.11), and
    /// MariaDB reads the hint as a comment.
    public func prepareReadOnly() async throws {
        guard !isClosed else { throw DriverError.notConnected }
        await turn.take()
        defer { turn.give() }
        let settings: [[BerryValue]]
        do {
            _ = try await textQuery("SET SESSION lock_wait_timeout = \(Self.readOnlyLockWaitSeconds)")
            settings = try await textQuery(
                "SELECT @@SESSION.lock_wait_timeout, @@SESSION.sql_mode, @@SESSION.character_set_client"
            )
            for control in Self.readOnlyPreamble {
                _ = try await textQuery(control)
            }
            try await endOwnTransaction("ROLLBACK")
        } catch {
            try? await endOwnTransaction("ROLLBACK")
            throw DriverError.readOnlySetupFailure(Self.mapError(error))
        }
        placeholderSession = try Self.readOnlySession(from: settings)
        if (try? await textQuery("DO 1; DO 1")) != nil {
            throw DriverError.readOnlyUnavailable("the server ran two statements sent as one")
        }
    }

    /// The session `prepareReadOnly()` reads back, from its one row of the
    /// lock wait, the SQL mode and the client character set.
    static func readOnlySession(from settings: [[BerryValue]]) throws -> MySQLPlaceholders.Session {
        guard settings.count == 1, let row = settings.first, row.count == 3 else {
            throw DriverError.readOnlyUnavailable("the session settings did not read back as one row of three values")
        }
        guard row[0].displayString == String(Self.readOnlyLockWaitSeconds) else {
            throw DriverError.readOnlyUnavailable("lock_wait_timeout did not read back as \(Self.readOnlyLockWaitSeconds)")
        }
        guard let sqlMode = text(of: row[1]), let characterSet = text(of: row[2]) else {
            throw DriverError.readOnlyUnavailable("sql_mode and character_set_client did not read back as text")
        }
        return MySQLPlaceholders.Session(sqlMode: sqlMode, characterSetClient: characterSet)
    }

    private static func text(of value: BerryValue) -> String? {
        switch value {
        case .text(let text): text
        case .bytes(let bytes): String(decoding: bytes, as: UTF8.self)
        default: nil
        }
    }

    /// By the session as `prepareReadOnly()` read it.
    public func valueForm(literals: String) -> ValueForm { placeholderSession.valueForm(literals: literals) }

    public nonisolated func executeReadOnly(_ sql: String, timeout: Duration) -> AsyncThrowingStream<ResultEvent, Error> {
        executeReadOnly(sql, parameters: [], timeout: timeout)
    }

    /// Every statement is sent as a prepared statement, so binds change
    /// nothing in how rows decode.
    public nonisolated func executeReadOnly(
        _ sql: String, parameters: [SQLParameter], timeout: Duration
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        PacedStream.make(reading: Self.event(from:)) { writer in
            self.start(writer) {
                await self.runReadOnly(sql, parameters: parameters, timeout: timeout, statementTurn: $0, writer: writer)
            }
        }
    }

    /// A text the allowlist refuses ends the call before the turn. The
    /// preamble, the statement and COMMIT run in one turn. A refused
    /// preamble, or a cancel during it, ends the call before the statement
    /// runs. The statement
    /// carries the server's own execution-time bound where the server has
    /// one (`statement(_:form:timeout:groupConcatMaxLength:)`).
    private func runReadOnly(
        _ statement: String, parameters: [SQLParameter], timeout: Duration, statementTurn: StatementTurn,
        writer: PacedWriter<Written>
    ) async {
        if let refusal = ReadOnlyAllowlist.mysql.refusal(of: statement) {
            writer.finish(throwing: refusal)
            return
        }
        // Without parameters the server refuses a placeholder that has
        // nothing bound (verified against MySQL 8.4.11 and MariaDB 11.8.9),
        // so only a statement with parameters is counted or refused, and a
        // text that `MySQLPlaceholders` cannot count still runs without them.
        if !parameters.isEmpty,
           let refusal = MySQLPlaceholders.refusal(of: statement, parameters: parameters.count, in: placeholderSession) {
            writer.finish(throwing: refusal)
            return
        }
        guard !isClosed else {
            writer.finish(throwing: DriverError.notConnected)
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        await turn.take()
        defer { turn.give() }
        guard statementTurn.begin() else {
            writer.finish(throwing: DriverError.cancelled)
            return
        }
        defer { statementTurn.end() }
        // `close()` may have started while this one waited for the turn.
        guard !isClosed else {
            writer.finish(throwing: DriverError.notConnected)
            return
        }
        let form = await serverForm()
        do {
            for control in Self.readOnlyPreamble {
                _ = try await connection.simpleQuery(control).get()
            }
        } catch {
            try? await endOwnTransaction("ROLLBACK")
            writer.finish(throwing: DriverError.readOnlySetupFailure(Self.mapError(error)))
            return
        }
        await afterReadOnlyPreamble?()
        cancelBox.started(by: statementTurn)
        do {
            let sql = Self.statement(statement, form: form, timeout: timeout, groupConcatMaxLength: nil)
            let zone = zoneOfRows(in: statement)
            forgetSettings(before: statement)
            var stats = try await stream(
                sql, binds: Self.binds(for: parameters), zone: zone, owner: statementTurn, clock: clock, started: started,
                into: writer
            )
            stats.showsTimestampsInUTC = zone != nil
            stats.timestampZones = timestampZones(of: statement, readIn: zone)
            // Before COMMIT, which a KILL on its way could end.
            await cancelBox.ended(by: statementTurn)
            try? await endOwnTransaction("COMMIT")
            writer.yield(.complete(stats))
            writer.finish()
        } catch {
            let isOwnStop = isCancelled(statementTurn) || Self.isPastTimeLimit(error)
            await cancelBox.ended(by: statementTurn)
            try? await endOwnTransaction("ROLLBACK")
            writer.finish(throwing: Self.mapError(error, isOwnStop: isOwnStop))
        }
    }

    static func binds(for parameters: [SQLParameter]) -> [MySQLData] {
        parameters.map { parameter in
            switch parameter {
            case .null: .null
            case .bool(let value): MySQLData(bool: value)
            case .int(let value): MySQLData(int: Int(value))
            case .double(let value): MySQLData(double: value)
            case .text(let value): MySQLData(string: value)
            }
        }
    }

    func holdAfterReadOnlyPreamble(_ hold: @escaping @Sendable () async -> Void) {
        afterReadOnlyPreamble = hold
    }
}

extension MySQLVersion {
    /// How the server sets a variable for one statement.
    var perStatementForm: MySQLDriverConnection.PerStatementForm {
        guard let release else { return .none }
        if isMariaDB { return release >= (10, 1, 2) ? .setStatement : .none }
        return release >= (8, 0, 3) ? .optimizerHints : .none
    }
}
