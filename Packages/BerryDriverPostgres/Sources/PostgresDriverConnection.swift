import BerryDriverKit
import Foundation
import Logging
import NIOCore
import NIOSSL
import PostgresNIO

/// What a cancel needs from outside the actor: Postgres cancels a statement
/// with `pg_cancel_backend(pid)` sent on a second connection, so the box
/// keeps the backend to send it to and the statements that may be stopped
/// there.
final class PostgresCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _backendPID: Int32?
    private var _transactionPID: Int32?
    private var running: [UUID: [String]] = [:]
    /// The statements of `running` that were asked to stop.
    private var cancelAsked: Set<UUID> = []
    /// Those a cancel is being sent for.
    private var cancelling: Set<UUID> = []
    /// The cancels sent to the server and not answered.
    private var unanswered: Set<UUID> = []
    /// Statements that wait for a cancel to be over, to start or to end.
    private var waiting: [(starts: Bool, continuation: CheckedContinuation<Void, Never>)] = []
    private var closed = false
    let config: ConnectionConfig

    init(config: ConnectionConfig) { self.config = config }

    /// The backend this connection's session runs on, or nil once the
    /// connection closed: the server may give the pid to another session
    /// from then on. A cancel still reads `backendPID`, because a statement
    /// can outlive the close of its connection on the server.
    var sessionPID: Int32? {
        lock.withLock { closed ? nil : _backendPID }
    }

    func markClosed() {
        lock.withLock { closed = true }
    }

    /// The backend read once after connect.
    var backendPID: Int32? {
        get { lock.withLock { _backendPID } }
        set { lock.withLock { _backendPID = newValue } }
    }

    /// The backend read inside the read-only transaction open now; nil
    /// outside one. A pooler in transaction mode keeps a transaction on one
    /// backend until it ends (https://www.pgbouncer.org/features.html), so
    /// while it is set it is the backend the running statement is on.
    var transactionPID: Int32? {
        get { lock.withLock { _transactionPID } }
        set { lock.withLock { _transactionPID = newValue } }
    }

    /// Records `sql` as running until `ended(_:)` is called with its `id`.
    /// Waits for a statement that is being cancelled to end: the server knows
    /// a statement only by its text, so the cancel would also end one with
    /// the same text that starts before it arrives.
    @discardableResult
    func started(_ sql: String, as id: UUID = UUID()) async -> UUID {
        while !update({
            guard mayStart else { return false }
            running[id] = [sql]
            return true
        }) { await cancelsAreOver(starts: true) }
        return id
    }

    /// Records that the running statement `id` is now sent as `sql`, the text
    /// the server shows. False when it was asked to stop, and `sql` must not
    /// be sent.
    func goesOn(as sql: String, _ id: UUID) -> Bool {
        update {
            guard !cancelAsked.contains(id) else { return false }
            running[id]?.append(sql)
            return true
        }
    }

    /// Returns whether the statement was asked to stop, and only once no
    /// cancel is on its way that could reach the next one.
    @discardableResult
    func ended(_ id: UUID) async -> Bool {
        let wasAsked = update {
            running[id] = nil
            return cancelAsked.remove(id) != nil
        }
        await cancelsAreOver(starts: false)
        return wasAsked
    }

    /// The backend to send a cancel to and the statements it is for, which
    /// count as asked to stop from here on: all that run, or only the one
    /// with `id`. Nil when none of them runs, no backend is known or a cancel
    /// is already being sent for them. The caller calls `cancelFinished(for:)`
    /// once it stops sending.
    func startCancel(of id: UUID? = nil) -> (pid: Int32, statements: Set<UUID>)? {
        update {
            let statements = Set(running.keys.filter { id == nil || $0 == id })
            guard !statements.isSubset(of: cancelling), let pid = _transactionPID ?? _backendPID else { return nil }
            cancelAsked.formUnion(statements)
            cancelling.formUnion(statements)
            return (pid, statements)
        }
    }

    /// The texts of those of `statements` that still run; nil when none does
    /// and the cancel must not be sent. Otherwise nothing starts or ends
    /// until `cancelAnswered(_:)` is called with the `id`.
    func sendCancel(for statements: Set<UUID>) -> (id: UUID, texts: [String])? {
        update {
            let texts = running.filter { statements.contains($0.key) }.flatMap(\.value)
            guard !texts.isEmpty else { return nil }
            let id = UUID()
            unanswered.insert(id)
            return (id, texts)
        }
    }

    func cancelAnswered(_ id: UUID) { update { _ = unanswered.remove(id) } }

    func cancelFinished(for statements: Set<UUID>) { update { cancelling.subtract(statements) } }

    private func cancelsAreOver(starts: Bool) async {
        await withCheckedContinuation { continuation in update { waiting.append((starts, continuation)) } }
    }

    /// Read with the lock held.
    private var mayStart: Bool { unanswered.isEmpty && cancelling.isDisjoint(with: running.keys) }

    /// Makes a change, then lets those go on that waited for it.
    private func update<T>(_ change: () -> T) -> T {
        let (value, ready): (T, [CheckedContinuation<Void, Never>]) = lock.withLock {
            let value = change()
            guard unanswered.isEmpty else { return (value, []) }
            let isFree = mayStart
            let ready = waiting.filter { isFree || !$0.starts }
            waiting.removeAll { isFree || !$0.starts }
            return (value, ready.map(\.continuation))
        }
        for continuation in ready { continuation.resume() }
        return value
    }

    /// Returns once no cancel is on its way, or `limit` has passed.
    func cancelsSettled(within limit: Duration) async {
        guard lock.withLock({ !cancelling.isEmpty }) else { return }
        // A task of its own, so that a cancelled caller waits as well.
        await Task {
            let deadline = ContinuousClock.now + limit
            while lock.withLock({ !cancelling.isEmpty }), ContinuousClock.now < deadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }.value
    }
}

/// A parameter sent as text with no type (OID 0), which the server reads as
/// the type its place in the statement gives it
/// (`PostgresDriverConnection.bindings(for:)`).
struct UntypedText: PostgresDynamicTypeEncodable {
    let value: String

    var psqlType: PostgresDataType { .null }
    var psqlFormat: PostgresFormat { .text }

    func encode<JSONEncoder: PostgresJSONEncoder>(
        into byteBuffer: inout ByteBuffer, context: PostgresEncodingContext<JSONEncoder>
    ) {
        byteBuffer.writeString(value)
    }
}

public actor PostgresDriverConnection: StatementBoundingConnection, CatalogReadScoping, ServerSessionIdentifying,
    AffectedRowCounting, ParameterBinding {
    public nonisolated let id = UUID()

    private var connection: PostgresConnection
    private(set) var config: ConnectionConfig
    private nonisolated let cancelBox: PostgresCancelBox
    private var isClosed = false
    /// Set by `boundEachStatement(by:)`.
    private var statementTimeout: Duration?
    /// A catalog read scope, with the turn of what reads in it: one statement
    /// or one scope inside it at a time, as on the connection itself.
    private struct OpenScope {
        let scope = CatalogReadScope()
        let turn = ConnectionTurn()
    }

    /// The open catalog read scopes. The first has the transaction, and each
    /// one after it a savepoint inside the one before.
    private var openScopes: [OpenScope] = []
    /// The user has a transaction open. Known only in read-only mode.
    private var holdsTransaction = false
    /// A scope, or a statement made outside every scope, holds the
    /// connection's turn until it ends: a statement sent
    /// while another scope's transaction is open would run inside it, and a
    /// transaction opened inside another would be ended by its COMMIT.
    private let turn = ConnectionTurn()
    /// Awaited between a read-only statement's preamble and the statement.
    /// That window is a few round trips wide and nothing on the server can
    /// hold it open, so this is how a test lands a cancel in it.
    private var afterReadOnlyPreamble: (@Sendable () async -> Void)?

    static let batchSize = 500
    /// A batch of large values is handed on before it has that many rows.
    static let batchBytes = 1 << 20
    private static let logger: Logger = {
        var logger = Logger(label: "berrydb.driver.postgres")
        logger.logLevel = .error
        return logger
    }()

    public init(config: ConnectionConfig) async throws {
        self.config = config
        self.cancelBox = PostgresCancelBox(config: config)
        self.connection = try await Self.makeRawConnection(config)
        endWaitsWhenClosed()
        await refreshBackendPID()
        guard config.isReadOnly else { return }
        do {
            try await prepareReadOnly()
        } catch {
            await close()
            throw error
        }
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

    /// What PostgresNIO dials and how it secures the connection. It dials
    /// `host`, or on an SSH profile the tunnel's Unix domain socket
    /// (`ConnectionConfig.tunnelSocketPath` says why not its TCP port), and
    /// sends and checks `tlsServerName`, which PostgresNIO 1.33.0 documents
    /// as "the server name to use for certificate validation and SNI"
    /// (PostgresConnection+Configuration.swift, `Options.tlsServerName`).
    /// Its Unix socket initializer turns TLS off; TLS set afterwards is
    /// negotiated the same way as over TCP (PostgresConnection.swift).
    static func connectionConfiguration(for config: ConnectionConfig) throws -> PostgresConnection.Configuration {
        guard let host = config.host else {
            throw DriverError.connectionFailed("Missing host")
        }
        let tlsMode: PostgresConnection.Configuration.TLS
        switch config.tlsMode {
        case .disable:
            tlsMode = .disable
        case .prefer:
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.certificateVerification = .none
            try Self.applySettings(&tls, config: config)
            tlsMode = .prefer(try NIOSSLContext(configuration: tls))
        case .require:
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.certificateVerification = .none
            try Self.applySettings(&tls, config: config)
            tlsMode = .require(try NIOSSLContext(configuration: tls))
        case .verifyCA, .verifyFull:
            // Verify the chain against the system trust store or a custom CA;
            // verifyCA additionally skips the hostname check.
            var tls = Self.verifyingTLS(mode: config.tlsMode, caCertPath: config.caCertPath)
            try Self.applySettings(&tls, config: config)
            tlsMode = .require(try NIOSSLContext(configuration: tls))
        }

        let username = config.username ?? "postgres"
        var pgConfig: PostgresConnection.Configuration
        if let socketPath = config.tunnelSocketPath {
            pgConfig = PostgresConnection.Configuration(
                unixSocketPath: socketPath, username: username, password: config.password, database: config.database
            )
            pgConfig.tls = tlsMode
        } else {
            pgConfig = PostgresConnection.Configuration(
                host: host, port: config.port ?? 5432,
                username: username, password: config.password, database: config.database,
                tls: tlsMode
            )
        }
        if config.tlsMode != .disable {
            pgConfig.options.tlsServerName = try config.sniServerName(checksHostName: config.tlsMode == .verifyFull)
        }
        pgConfig.options.additionalStartupParameters = Self.startupParameters(for: config)
        return pgConfig
    }

    private static func makeRawConnection(_ config: ConnectionConfig) async throws -> PostgresConnection {
        if !config.trustedCertificates.isEmpty {
            return try await makeRawConnection(config, to: config.trustedCertificates)
        }
        var pgConfig = try connectionConfiguration(for: config)
        let forms = passwordForms(config.password)
        for (index, password) in forms.enumerated() {
            pgConfig.password = password
            do {
                guard config.longestMessage != nil else {
                    return try await PostgresConnection.connect(configuration: pgConfig, id: 1, logger: logger)
                }
                // PostgresNIO lets no handler onto a channel it opens.
                var onChannel = try await PostgresConnection.Configuration(
                    establishedChannel: PostgresKnownServer.dial(config), tls: pgConfig.tls, username: pgConfig.username,
                    password: password, database: pgConfig.database)
                onChannel.options = pgConfig.options
                return try await signIn(onChannel, config)
            } catch {
                guard index < forms.count - 1, isRefusedSignIn(error) else {
                    throw DriverError.connectionFailed(Self.describe(error))
                }
            }
        }
        throw DriverError.connectionFailed("Missing password")
    }

    /// Signs in on a channel whose TLS handshake `certificates` have already
    /// decided about. Each form of the password gets a channel of its own.
    private static func makeRawConnection(
        _ config: ConnectionConfig, to certificates: [TrustedCertificate]
    ) async throws -> PostgresConnection {
        let forms = passwordForms(config.password)
        for (index, password) in forms.enumerated() {
            do {
                let channel = try await PostgresKnownServer.channel(to: certificates, config)
                var pgConfig = PostgresConnection.Configuration(
                    establishedChannel: channel, tls: .disable, username: config.username ?? "postgres",
                    password: password, database: config.database)
                pgConfig.options.additionalStartupParameters = startupParameters(for: config)
                return try await signIn(pgConfig, config)
            } catch let error as DriverError {
                throw error
            } catch {
                guard index < forms.count - 1, isRefusedSignIn(error) else {
                    throw DriverError.connectionFailed(Self.describe(error))
                }
            }
        }
        throw DriverError.connectionFailed("Missing password")
    }

    /// Signs in on the channel of `pgConfig`, and closes it where that fails.
    private static func signIn(
        _ pgConfig: PostgresConnection.Configuration, _ config: ConnectionConfig
    ) async throws -> PostgresConnection {
        guard let channel = pgConfig.establishedChannel else { throw DriverError.notConnected }
        do {
            if let limit = config.longestMessage {
                try await PostgresMessageLimit.install(on: channel, limit, asksForTLS: pgConfig.tls.isAllowed)
            }
            return try await PostgresConnection.connect(on: channel.eventLoop, configuration: pgConfig, id: 1, logger: logger)
        } catch {
            channel.close(promise: nil)
            throw error
        }
    }

    /// The password in the forms to try, in order. SCRAM-SHA-256 takes it
    /// after SASLprep, which libpq applies and PostgresNIO 1.33.0 leaves out
    /// (a TODO in
    /// https://github.com/vapor/postgres-nio/blob/main/Sources/PostgresNIO/Utilities/SASLAuthentication%2BSCRAM-SHA256.swift).
    /// Every other method takes it as it was typed, and the method is not
    /// known before. Nearly every password has one form. Goes once PostgresNIO
    /// prepares it.
    static func passwordForms(_ password: String?) -> [String?] {
        // Compared as bytes: `==` takes a letter and its decomposed form for
        // the same text.
        guard let password, let prepared = try? SASLprep.prepare(password), !prepared.isEmpty,
              !prepared.utf8.elementsEqual(password.utf8)
        else { return [password] }
        return [prepared, password]
    }

    /// `invalid_password` or `invalid_authorization_specification`, which
    /// methods such as LDAP answer with (`auth_failed` in PostgreSQL's
    /// `src/backend/libpq/auth.c`).
    private static func isRefusedSignIn(_ error: any Error) -> Bool {
        guard let state = (error as? PSQLError)?.serverInfo?[.sqlState] else { return false }
        return state == "28P01" || state == "28000"
    }

    /// Reads the types of the database along with the backend, which saves the
    /// connection a round trip. A server that only speaks the protocol of
    /// PostgreSQL may not have those catalogs.
    private func refreshBackendPID() async {
        do {
            let rows = try await send(PostgresQuery(unsafeSQL: "SELECT pg_backend_pid(), \(Self.textTypesSQL)"))
            for try await (pid, types) in rows.decode((Int32, String).self) {
                cancelBox.backendPID = pid
                takeTextTypes(types)
            }
        } catch {
            do {
                for try await pid in try await send("SELECT pg_backend_pid()").decode(Int32.self) { cancelBox.backendPID = pid }
            } catch {
                cancelBox.backendPID = nil
            }
        }
    }

    /// The types made in the database whose binary form is their text:
    /// `enum_send` and `citextsend` write the characters and nothing else
    /// (PostgreSQL's `src/backend/utils/adt/enum.c`,
    /// `contrib/citext/citext--1.4.sql`).
    private var textTypes: Set<UInt32> = []
    /// Whether the server has the catalogs of the types. A query it refuses
    /// would end the user's open transaction.
    private var hasTypeCatalogs = false
    /// Types that were looked up and are not among them.
    private var otherTypes: Set<UInt32> = []
    /// The first number of a type that is not built in (`FirstNormalObjectId`
    /// in PostgreSQL's `src/include/access/transam.h`).
    private static let firstOwnType: UInt32 = 16384

    private static let textTypesSQL = """
        array_to_string(ARRAY(SELECT enumtypid::int8 FROM pg_catalog.pg_enum \
        UNION SELECT oid::int8 FROM pg_catalog.pg_type WHERE typname = 'citext' AND typtype = 'b'), ',')
        """

    private func takeTextTypes(_ list: String) {
        textTypes = Set(list.split(separator: ",").compactMap { UInt32($0) })
        hasTypeCatalogs = true
    }

    /// Reads the types again once a result has one that was made after the
    /// connection was opened. The next result shows its values.
    private func lookUp(_ types: Set<UInt32>) async {
        let new = types.filter { $0 >= Self.firstOwnType }.subtracting(textTypes).subtracting(otherTypes)
        guard hasTypeCatalogs, !new.isEmpty, let rows = try? await send(PostgresQuery(unsafeSQL: "SELECT \(Self.textTypesSQL)")) else { return }
        do {
            for try await list in rows.decode(String.self) { takeTextTypes(list) }
            otherTypes.formUnion(new.subtracting(textTypes))
        } catch {
            // The transaction can have failed. The next result asks again.
        }
    }

 /// Test hook: exposes whether the cancel precondition holds.
    public nonisolated var debugBackendPID: Int32? { cancelBox.backendPID }

    /// The backend read at connect, and again after a reconnect. Behind a
    /// pooler in transaction mode the statements of this connection can
    /// run on other backends (https://www.pgbouncer.org/features.html), so
    /// there the value names only the backend that answered the read.
    public nonisolated var serverSessionID: ServerSessionID? {
        cancelBox.sessionPID.map { ServerSessionID(Int64($0)) }
    }

    /// Test hook: makes the backend read at connect another session's, as a
    /// pooler in transaction mode does once it hands that backend on.
    nonisolated func pointCancelForTesting(at pid: Int32) {
        cancelBox.backendPID = pid
    }

    /// Test hook: whether PostgresNIO has seen the connection close, so a
    /// test can wait for that before it sends a statement.
    var connectionClosedForTesting: Bool { connection.isClosed }

 // MARK: - Execute

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        StatementTurn.stream(stop: { self.cancel($0.id) }) { statement, continuation in
            await self.run(sql: sql, statement: statement, continuation: continuation)
        }
    }

    public nonisolated func execute(
        _ sql: String, binding: [TypedParameter], in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        StatementTurn.stream(stop: { self.cancel($0.id) }) { statement, continuation in
            await self.run(sql: sql, parameters: binding.map(\.value), statement: statement, continuation: continuation)
        }
    }

    /// `database` is not compared: a PostgreSQL connection stays in the
    /// database it was opened on.
    public nonisolated func executeCountingRows(
        _ sql: String, in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        StatementTurn.stream(stop: { self.cancel($0.id) }) { statement, continuation in
            await self.runCounting(sql, statement: statement, continuation: continuation)
        }
    }

    private func runCounting(
        _ sql: String, statement: StatementTurn, continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        guard !isClosed else {
            continuation.finish(throwing: DriverError.notConnected)
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let affected = try await inTurn {
                try await inReadOnlyMode(sql) { try await recorded(sql, of: statement) { try await rowsAffected(by: sql) } }
            }
            continuation.yield(.complete(QueryStats(rowsAffected: affected, duration: clock.now - started)))
            continuation.finish()
        } catch {
            continuation.finish(throwing: Self.mapError(error))
        }
    }

    private func run(
        sql: String, parameters: [SQLParameter] = [], statement: StatementTurn,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        guard !isClosed else {
            continuation.finish(throwing: DriverError.notConnected)
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        do {
            try await inTurn {
                if TransactionDialect.postgres.mayRollBackInsteadOfCommitting(sql) {
                    try await inReadOnlyMode(sql) { try await recorded(sql, of: statement) { try await commit(sql) } }
                } else {
                    let read = StatementRead(sql: sql, parameters: parameters, statement: statement, continuation: continuation)
                    // A refusal ends the read-only transaction around the
                    // statement, so each attempt has one of its own.
                    if let refusal = try await inReadOnlyMode(sql, { try await stream(read) }),
                       let again = try await inReadOnlyMode(sql, { try await stream(read, askingFirst: true, after: refusal) }) {
                        throw again
                    }
                }
            }
            // The row sequence `streamRows` reads does not hand on the
            // command tag, which has the number of affected rows.
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: clock.now - started)))
            continuation.finish()
        } catch {
            continuation.finish(throwing: Self.mapError(error))
        }
    }

    /// Runs `body`, which sends `sql`, with the statement recorded as running,
    /// so that a cancel finds it. The server ends a statement with the same
    /// SQLSTATE for a cancel, for its own `statement_timeout` and for a
    /// cancel by somebody else; only here is it known which one it was.
    /// `statement` is the user's, which one stream can stop.
    /// `limit` is the time the app itself gave the statement. A catalog read
    /// scope has one as well.
    private func recorded<T: Sendable>(
        _ sql: String, of statement: StatementTurn = StatementTurn(), limit: Duration? = nil,
        _ body: () async throws -> T
    ) async throws -> T {
        guard statement.begin() else { throw DriverError.cancelled }
        defer { statement.end() }
        let running = await cancelBox.started(sql, as: statement.id)
        // Stop, pressed while this waited to start, found nothing to end.
        guard !Task.isCancelled, !statement.isCancelled else {
            await cancelBox.ended(running)
            throw DriverError.cancelled
        }
        let began = ContinuousClock.now
        let result: Result<T, any Error>
        do { result = .success(try await body()) } catch { result = .failure(error) }
        let isPastLimit = limit.map { ContinuousClock.now - began >= $0 } ?? !openScopes.isEmpty
        let isCancelled = Task.isCancelled
        if isCancelled {
            // A cancelled task stops reading at once, while the server goes
            // on with the statement until the cancel arrives. An answer to
            // the next one says that it has ended.
            await Task { _ = try? await command("SELECT 1") }.value
        }
        let isAsked = await cancelBox.ended(running) || isCancelled
        return try result.mapError { Self.mapError($0, isOwnStop: isAsked || isPastLimit) }.get()
    }

    /// A statement on its way to the reader of `continuation`.
    private struct StatementRead {
        let sql: String
        var parameters: [SQLParameter] = []
        let statement: StatementTurn
        /// See `recorded`.
        var limit: Duration?
        let continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    }

    /// Streams the rows of `read`, with the columns cast that only have a text
    /// form. Returns the server's refusal of such a column when no row was
    /// handed on, so that the statement can be sent once more with
    /// `askingFirst`; outside a transaction the server has undone whatever it
    /// did.
    ///
    /// `refusal` is that of the first attempt. It is thrown when the columns
    /// cannot be told, for example because the refusal ended the user's
    /// transaction.
    private func stream(
        _ read: StatementRead, askingFirst: Bool = false, after refusal: DriverError? = nil
    ) async throws -> DriverError? {
        var cast: PostgresTextColumns?
        if askingFirst || PostgresTextColumns.mayBeNeeded(by: read.sql) { cast = try await textColumns(of: read) }
        if cast == nil, let refusal { throw refusal }
        let sent = cast?.sql ?? read.sql
        var hasHandedOnRows = false
        do {
            let types = try await recorded(sent, of: read.statement, limit: read.limit) {
                try await streamRows(
                    sent, parameters: read.parameters, columns: cast?.columns, into: read.continuation,
                    hasHandedOnRows: &hasHandedOnRows
                )
            }
            await lookUp(types)
            return nil
        } catch DriverError.queryFailed(let message, let code, var fields?) {
            // A place in the text that was sent is none in the user's.
            if cast != nil { fields.place = nil }
            let error = DriverError.queryFailed(message: message, code: code, fields: fields)
            guard fields.needsTextCast, cast == nil, !hasHandedOnRows else { throw error }
            return error
        }
    }

    /// `read` with its columns cast that have no binary form; nil when there
    /// is none, or the statement is no query or fails, which it then says
    /// itself. A savepoint keeps a failure here from ending an open
    /// transaction.
    private func textColumns(of read: StatementRead) async throws -> PostgresTextColumns? {
        var isInTransaction = true
        do {
            try await command("SAVEPOINT berrydb_columns")
        } catch {
            guard Self.transactionState(savepointRefusedWith: (error as? PSQLError)?.serverInfo?[.sqlState]) == .none
            else { return nil }
            isInTransaction = false
        }
        do {
            let question = PostgresTextColumns.question(about: read.sql)
            let columns = try await recorded(question, of: read.statement, limit: read.limit) {
                let rows = try await send(PostgresQuery(unsafeSQL: question, binds: Self.bindings(for: read.parameters)))
                for try await _ in rows {}
                return rows.columns.map { (name: $0.name, type: $0.dataType) }
            }
            var types: Set<UInt32> = []
            if !columns.isEmpty {
                let query = PostgresTextColumns.typesWithoutBinaryForm(among: Set(columns.map(\.type.rawValue)))
                for try await type in try await send(PostgresQuery(unsafeSQL: query)).decode(Int64.self) {
                    if let type = UInt32(exactly: type) { types.insert(type) }
                }
            }
            if isInTransaction { try await command("RELEASE SAVEPOINT berrydb_columns") }
            return types.isEmpty ? nil : PostgresTextColumns(of: read.sql, columns: columns, asText: types)
        } catch {
            if isInTransaction {
                try? await command("ROLLBACK TO SAVEPOINT berrydb_columns")
                try? await command("RELEASE SAVEPOINT berrydb_columns")
            }
            if case DriverError.cancelled = error { throw error }
            return nil
        }
    }

    /// Streams the rows of `sql` into `continuation` in batches, leaving the
    /// stream open for the caller to complete. `columns` are those to name
    /// when they are not the ones of `sql`. Returns the types of the columns.
    private func streamRows(
        _ sql: String, parameters: [SQLParameter], columns: [ColumnMeta]?,
        into continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation, hasHandedOnRows: inout Bool
    ) async throws -> Set<UInt32> {
        let rows = try await send(PostgresQuery(unsafeSQL: sql, binds: Self.bindings(for: parameters)))
        var sentColumns = false
        var types: Set<UInt32> = []
        let textTypes = textTypes
        var batch: [[BerryValue]] = []
        batch.reserveCapacity(Self.batchSize)
        var held = 0

        for try await row in rows {
            let cells = Array(row)
            if !sentColumns {
                sentColumns = true
                types = Set(cells.map(\.dataType.rawValue))
                continuation.yield(.columns(columns ?? cells.map {
                    ColumnMeta(name: $0.columnName, declaredType: String(describing: $0.dataType))
                }))
            }
            let values = cells.map { Self.berryValue(from: $0, textTypes: textTypes) }
            held += values.reduce(0) { $0 + $1.heldBytes }
            batch.append(values)
            if batch.count >= Self.batchSize || held >= Self.batchBytes {
                continuation.yield(.rows(batch))
                hasHandedOnRows = true
                batch.removeAll(keepingCapacity: true)
                held = 0
                await Task.yield()
            }
        }
        if !batch.isEmpty { continuation.yield(.rows(batch)) }
        return types
    }

    /// The command tag of a statement that returns no rows. PostgresNIO
    /// 1.33.0 hands it on only through its future-based `query`; for the
    /// async one see https://github.com/vapor/postgres-nio/issues/504 and
    /// https://github.com/vapor/postgres-nio/issues/525. Once a release has
    /// the metadata on its row sequence, `streamRows` can report the count and
    /// this can go.
    private func rowsAffected(by sql: String) async throws -> Int64? {
        try requireOpenConnection()
        return try await connection.query(PostgresQuery(unsafeSQL: sql), logger: Self.logger) { _ in }
            .map { $0.rows.map(Int64.init) }
            .get()
    }

    /// Runs a statement that asks to commit, and throws `commitRolledBack`
    /// when the server rolled the transaction back instead. The command tag
    /// tells: for a failed transaction the effect of COMMIT is "identical to
    /// that of ROLLBACK, including the command tag output"
    /// (https://www.postgresql.org/docs/current/sql-commit.html). A savepoint
    /// sent first would not do: it is refused outside a transaction too, and
    /// costs every COMMIT a round trip.
    ///
    /// PostgresNIO 1.33.0 gives the tag only through its future-based
    /// `query`, whose rows come without back-pressure; these statements
    /// return none.
    private func commit(_ sql: String) async throws {
        try requireOpenConnection()
        let tag = try await connection.query(PostgresQuery(unsafeSQL: sql), logger: Self.logger) { _ in }
            .map { $0.command }
            .get()
        if tag == "ROLLBACK" { throw DriverError.commitRolledBack }
    }

    /// Every value is sent as text with no type (OID 0), and the server
    /// gives each parameter the type its place in the statement asks for, as
    /// for a client that sends no parameter types
    /// (https://www.postgresql.org/docs/current/protocol-message-formats.html#PROTOCOL-MESSAGE-FORMATS-PARSE).
    /// A NULL already goes without a type (`appendNull()`, PostgresNIO
    /// 1.33.0). Verified against PostgreSQL 16.15, where the server accepts
    /// `inf` and `nan`, as Swift writes a Double, for float8 and numeric:
    /// - A parameter the statement never uses is left without a type, which
    ///   fails the statement with "could not determine data type of
    ///   parameter". Sent with its type, it was accepted and ignored, so a
    ///   statement given too many parameters ran.
    /// - A number compares with a varchar column, which has no operator for
    ///   bigint, and a double with a numeric column exactly, where float8
    ///   compared each numeric rounded to a double.
    /// - A double that is a whole number goes as an integer where that is
    ///   the same number (`text(of:)`): an integer column refuses `3.0`, as
    ///   Swift writes the double, with "invalid input syntax for type
    ///   integer", and float8 and numeric read `3` as well.
    /// - The cost: a parameter with nothing around it to give it a type is
    ///   read as text (`SELECT $1` returns the text `1`), and where text
    ///   does not fit, as in `$1 + $2`, the statement fails until a cast
    ///   gives the parameter a type (`$1::int8 + $2`).
    /// The text a double is sent as. A whole number that is the same number
    /// as Swift's shortest form of the double goes as an integer, which an
    /// integer column reads and which float8 and numeric read as the same
    /// value. Any other double keeps Swift's shortest form: a whole number
    /// past 2^53 whose exact value differs from that form (2^60 + 1 as a
    /// double prints as `1.152921504606847e+18`, exactly
    /// 1152921504606846976) then reaches numeric as the decimal it reads
    /// today, and negative zero keeps its sign, which float8 keeps (verified
    /// against PostgreSQL 16.15: `'-0.0'::float8` is `-0`, `'0'::float8` is
    /// `0`).
    static func text(of value: Double) -> String {
        let shortest = String(value)
        guard !(value == 0 && value.sign == .minus), let integer = Int64(exactly: value),
              Decimal(string: shortest) == Decimal(integer)
        else { return shortest }
        return String(integer)
    }

    static func bindings(for parameters: [SQLParameter]) -> PostgresBindings {
        var bindings = PostgresBindings(capacity: parameters.count)
        for parameter in parameters {
            switch parameter {
            case .null: bindings.appendNull()
            case .bool(let value): bindings.append(UntypedText(value: value ? "true" : "false"))
            case .int(let value): bindings.append(UntypedText(value: String(value)))
            case .double(let value): bindings.append(UntypedText(value: text(of: value)))
            case .text(let value): bindings.append(UntypedText(value: value))
            }
        }
        return bindings
    }

 // MARK: - Value mapping (no information loss)

    static func berryValue(from cell: PostgresCell, textTypes: Set<UInt32> = []) -> BerryValue {
        guard cell.bytes != nil else { return .null }
        do {
            switch cell.dataType {
            case .bool:
                return .bool(try cell.decode(Bool.self))
            case .int2:
                return .int(Int64(try cell.decode(Int16.self)))
            case .int4:
                return .int(Int64(try cell.decode(Int32.self)))
            case .int8:
                return .int(try cell.decode(Int64.self))
            case .float4:
                return .double(Double(try cell.decode(Float.self)))
            case .float8:
                return .double(try cell.decode(Double.self))
            case .numeric:
                return numericValue(from: cell)
            case .text, .varchar, .bpchar, .name:
                return .text(try cell.decode(String.self))
            case .bytea:
                return .bytes(Data(try cell.decode(ByteBuffer.self).readableBytesView))
            case .uuid:
                return .uuid(try cell.decode(UUID.self))
            case .date:
                return dateValue(from: cell)
            case .timestamp:
                return try timestampText(from: cell).map(BerryValue.text) ?? .timestamp(cell.decode(Date.self), hasTimezone: false)
            case .timestamptz:
                return try timestampText(from: cell).map(BerryValue.text) ?? .timestamp(cell.decode(Date.self), hasTimezone: true)
            case .time, .timetz:
                return timeText(from: cell).map(BerryValue.text) ?? unknownValue(from: cell)
            case .json, .jsonb:
                return .json(try cell.decode(String.self))
            case .bit, .varbit:
                return bitDigits(from: cell).map(BerryValue.text) ?? unknownValue(from: cell)
            default:
                if textTypes.contains(cell.dataType.rawValue) { return .text(try cell.decode(String.self)) }
                return unknownValue(from: cell)
            }
        } catch {
            // Decode failure → keep the raw bytes instead of crashing/losing data.
            return unknownValue(from: cell)
        }
    }

    /// The digits of a `bit` or `bit varying`, which the wire has as their
    /// number in 32 bits and then the bits from the left (`bit_send` in
    /// PostgreSQL's `src/backend/utils/adt/varbit.c`).
    private static func bitDigits(from cell: PostgresCell) -> String? {
        guard cell.format == .binary, var bytes = cell.bytes, let count = bytes.readInteger(as: Int32.self).map(Int.init),
              count >= 0, bytes.readableBytes == (count + 7) / 8
        else { return nil }
        var digits = ""
        for byte in bytes.readableBytesView {
            let bits = String(byte, radix: 2)
            digits += String(repeating: "0", count: 8 - bits.count) + bits
        }
        return String(digits.prefix(count))
    }

    /// A `numeric` as the server prints it, `1.50` with its last zero.
    /// PostgresNIO decodes one to a `Decimal`, which drops that zero and keeps
    /// 38 digits and exponents down to -128
    /// (https://developer.apple.com/documentation/foundation/decimal). Beyond
    /// that version 1.33.0 rounds or, for `1e1000`, ends the process
    /// (https://github.com/vapor/postgres-nio/pull/729), and it reads `NaN`
    /// and the infinities as 0. A release with that pull request throws for
    /// `1e1000`, which cannot show the value either, so this stays as long as
    /// `Decimal` is what the library decodes to.
    private static func numericValue(from cell: PostgresCell) -> BerryValue {
        guard let bytes = cell.bytes else { return .null }
        let text = cell.format == .binary
            ? numericText(bytes) : bytes.getString(at: bytes.readerIndex, length: bytes.readableBytes)
        return text.map(BerryValue.decimal) ?? unknownValue(from: cell)
    }

    /// The wire has the number of digit groups, the position of the first
    /// one, the sign and the digits after the point, each in 16 bits, then
    /// the groups of four decimal digits (`numeric_send` and `NUMERIC_NAN`,
    /// `NUMERIC_PINF`, `NUMERIC_NINF` in PostgreSQL's
    /// `src/backend/utils/adt/numeric.c`).
    private static func numericText(_ bytes: ByteBuffer) -> String? {
        var bytes = bytes
        guard let count = bytes.readInteger(as: UInt16.self), let first = bytes.readInteger(as: Int16.self),
              let sign = bytes.readInteger(as: UInt16.self), let scale = bytes.readInteger(as: UInt16.self)
        else { return nil }
        switch sign {
        case 0xC000: return "NaN"
        case 0xD000: return "Infinity"
        case 0xF000: return "-Infinity"
        default: break
        }
        let groups = (0..<Int(count)).map { _ in bytes.readInteger(as: UInt16.self) ?? 0 }
        // Each group is four decimal digits.
        guard groups.allSatisfy({ $0 < 10_000 }) else { return nil }
        func digits(at position: Int) -> String {
            let group = groups.indices.contains(position) ? String(groups[position]) : ""
            return String(repeating: "0", count: 4 - group.count) + group
        }
        let weight = Int(first)
        let whole = (0..<max(weight + 1, 0)).map(digits).joined().drop { $0 == "0" }
        let fraction = (0..<(Int(scale) + 3) / 4).map { digits(at: weight + 1 + $0) }.joined().prefix(Int(scale))
        return (sign == 0x4000 ? "-" : "") + (whole.isEmpty ? "0" : whole) + (fraction.isEmpty ? "" : "." + fraction)
    }

    /// A `date` as its calendar day, not an instant: decoded as a `Date` at
    /// midnight UTC it displays as the day before in a time zone west of
    /// UTC. The binary wire value is a signed count of days from 2000-01-01,
    /// and `infinity` and `-infinity` are the largest and smallest 32-bit
    /// values (`DATEVAL_NOEND` and `DATEVAL_NOBEGIN` in PostgreSQL's
    /// `src/include/utils/date.h`); those two are kept as the words the
    /// server reads back. The day is computed on the proleptic Gregorian
    /// calendar the server uses for every date
    /// (https://www.postgresql.org/docs/current/datetime-units-history.html).
    /// It does not accept the year 0 as input, so a date before year 1 is kept
    /// as the text PostgreSQL writes for it, such as `0044-03-15 BC`
    /// (https://www.postgresql.org/docs/current/datatype-datetime.html#DATATYPE-DATETIME-OUTPUT).
    static func dateValue(from cell: PostgresCell) -> BerryValue {
        guard cell.format == .binary, var buffer = cell.bytes, buffer.readableBytes == 4,
              let days = buffer.readInteger(as: Int32.self) else {
            return unknownValue(from: cell)
        }
        if days == .max { return .text("infinity") }
        if days == .min { return .text("-infinity") }
        let (year, month, day) = BerryValue.day(since1970: Int(days) + daysTo2000)
        if year < 1 { return .text(String(format: "%04d-%02d-%02d BC", 1 - year, month, day)) }
        return .date(DateComponents(year: year, month: month, day: day))
    }

    /// From 1970-01-01 to 2000-01-01, where the server counts from.
    private static let daysTo2000 = 10_957

    /// The text of a timestamp that a `Date` does not hold: the infinities,
    /// which are the largest and the smallest count (`DT_NOEND` and
    /// `DT_NOBEGIN` in PostgreSQL's `src/include/datatype/timestamp.h`), and a
    /// time so far from 1970 that a `Double` of its seconds loses the
    /// microseconds. Written as `BerryValue.displayString` writes the others.
    /// The wire has the microseconds from 2000-01-01, for `timestamptz` in UTC
    /// (`timestamp_send` in `src/backend/utils/adt/timestamp.c`).
    private static func timestampText(from cell: PostgresCell) -> String? {
        guard cell.format == .binary, var bytes = cell.bytes, bytes.readableBytes == 8, let count = bytes.readInteger(as: Int64.self)
        else { return nil }
        if count == .max { return "infinity" }
        if count == .min { return "-infinity" }
        let second: Int64 = 1_000_000, dayLength = 86_400 * second
        // 2^32 seconds from 1970, where `displayString` begins to round.
        let distance = abs(count / second + 946_684_800)
        guard distance >= 4_294_967_296 else { return nil }
        // From the remainder, since the start of the earliest day is a count
        // below the smallest one.
        let remainder = count % dayLength
        let days = count / dayLength - (remainder < 0 ? 1 : 0)
        let rest = remainder < 0 ? remainder + dayLength : remainder
        let (year, month, day) = BerryValue.day(since1970: Int(days) + daysTo2000)
        let date = String(format: "%04d-%02d-%02d", year < 1 ? 1 - year : year, month, day)
        let clock = clockText(rest)
        let isMoment = cell.dataType == .timestamptz
        return year < 1 ? "\(date) \(clock)\(isMoment ? "+00" : "") BC" : "\(date)T\(clock)\(isMoment ? "Z" : "")"
    }

    /// `HH:MM:SS`, with a fraction when there is one.
    private static func clockText(_ microseconds: Int64) -> String {
        let seconds = microseconds / 1_000_000, fraction = microseconds % 1_000_000
        let text = String(format: "%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
        guard fraction > 0 else { return text }
        return text + (fraction % 1000 == 0 ? String(format: ".%03lld", fraction / 1000) : String(format: ".%06lld", fraction))
    }

    /// A `time` is sent as the microseconds of the day, and a `timetz` as that
    /// and the seconds its zone is west of UTC (`time_send` and `timetz_send`
    /// in PostgreSQL's `src/backend/utils/adt/date.c`).
    private static func timeText(from cell: PostgresCell) -> String? {
        guard cell.format == .binary, var bytes = cell.bytes, let count = bytes.readInteger(as: Int64.self) else { return nil }
        let text = clockText(count)
        guard cell.dataType == .timetz else { return text }
        guard let west = bytes.readInteger(as: Int32.self) else { return nil }
        let east = west.magnitude
        var zone = String(format: "%@%02d:%02d", west > 0 ? "-" : "+", east / 3600, east / 60 % 60)
        if east % 60 != 0 { zone += String(format: ":%02d", east % 60) }
        return text + zone
    }

    private static func unknownValue(from cell: PostgresCell) -> BerryValue {
        // Text format can be shown as a string — friendlier than hex.
        if cell.format == .text, let bytes = cell.bytes,
           let string = bytes.getString(at: bytes.readerIndex, length: bytes.readableBytes) {
            return .text(string)
        }
        let data = cell.bytes.map { Data($0.readableBytesView) } ?? Data()
        return .unknown(raw: data, typeName: String(describing: cell.dataType))
    }

    /// `isOwnStop` is false when nothing here can have stopped the statement.
    static func mapError(_ error: Error, isOwnStop: Bool = true) -> DriverError {
        if let driverError = error as? DriverError { return driverError }
        if let psql = error as? PSQLError {
            // Of `PostgresMessageLimit`.
            if let refusal = psql.underlying as? DriverError { return refusal }
            guard let serverInfo = psql.serverInfo else { return clientError(psql.code) }
            return serverError(isOwnStop: isOwnStop) { serverInfo[$0] }
        }
        return .queryFailed(message: describe(error), code: nil)
    }

    /// The error whose fields `value` reads
    /// (https://www.postgresql.org/docs/16/protocol-error-fields.html).
    static func serverError(isOwnStop: Bool = true, _ value: (PSQLError.ServerInfo.Field) -> String?) -> DriverError {
        let state = value(.sqlState)
        if state == "57014", isOwnStop { return .cancelled }   // query_canceled
        // After FATAL the server ends the session, for example when an
        // administrator terminates it (57P01) or it shuts down (57P02).
        if ["FATAL", "PANIC"].contains(value(.severity)) {
            return .connectionLost(value(.message) ?? "PostgreSQL server error \(state ?? "")")
        }
        var fields = ServerErrorFields()
        fields.code = state
        fields.isStop = state == "57014" || state == "55P03"   // lock_not_available
        fields.isRefusal = state == "42501"   // insufficient_privilege
        fields.needsTextCast = state == "42883" && textOnlyRoutines.contains(value(.routine) ?? "")
        // In characters from 1. An error in a statement the server made
        // itself has `internalPosition` instead.
        fields.place = value(.position).flatMap { Int($0) }.map(ErrorPlace.scalar)
        fields.detail = value(.detail)
        fields.hint = value(.hint)
        fields.context = value(.locationContext)
        fields.internalQuery = value(.internalQuery)
        fields.schema = value(.schemaName)
        fields.table = value(.tableName)
        fields.column = value(.columnName)
        fields.constraint = value(.constraintName)
        fields.dataType = value(.dataTypeName)
        // The server sends the message (M) and SQLSTATE (C) fields in every
        // error; the fixed fallback keeps PostgresNIO's debug text out of a
        // statement's error even from a server that does not.
        let message = value(.message) ?? "PostgreSQL server error \(state ?? "with no SQLSTATE")"
        return .queryFailed(message: message, code: nil, fields: fields)
    }

    /// The functions of the server that refuse a type without a binary form,
    /// such as `aclitem` in `pg_class.relacl`: the first for a column of the
    /// type or one inside a row, the second for an array, the third for a range.
    /// The code alone is also that of a function that does not exist, and the
    /// message can be translated. Verified against PostgreSQL 16.16 and 19.0.
    /// Only an error in the user's open transaction, which the refusal ended,
    /// still comes through; see `PostgresTextColumns`.
    private static let textOnlyRoutines: Set = ["getTypeBinaryOutputInfo", "array_send", "get_range_io_data"]

    /// A `PSQLError` without server information is PostgresNIO's own, and
    /// `String(reflecting:)` of it is its `debugDescription`, which carries
    /// the underlying error, the file and line of the call and the query with
    /// its binds (PostgresNIO 1.33.0), so only the code is shown.
    ///
    /// The connection-level codes say the connection is gone. Verified
    /// against PostgreSQL 16.15: a connection whose socket ended while a
    /// statement ran failed the statement with `serverClosedConnection` on a
    /// FIN and `connectionError` on a reset. `clientClosedConnection` fails a
    /// statement sent after the connection began closing, and
    /// `uncleanShutdown` reads "Unexpected connection close" in PostgresNIO's
    /// own mapping (`toPostgresError()`). `queryCancelled` is raised when the
    /// reader of a statement's rows goes away, and the connection stays open
    /// (`ConnectionStateMachine.shouldCloseConnection`).
    /// `messageDecodingFailure`, `unexpectedBackendMessage` and
    /// `invalidCommandTag` stay a failed statement although PostgresNIO
    /// closes the connection after them: the statement failed on a protocol
    /// error, which its code names, and the next statement reports the lost
    /// connection through the closed-connection check in `send(_:)`.
    static func clientError(_ code: PSQLError.Code) -> DriverError {
        switch code {
        case .serverClosedConnection, .clientClosedConnection, .connectionError, .uncleanShutdown:
            .connectionLost("PostgreSQL client error: \(code)")
        case .queryCancelled:
            .cancelled
        default:
            .queryFailed(message: "PostgreSQL client error: \(code)", code: nil)
        }
    }

    private static func describe(_ error: Error) -> String {
        (error as? PSQLError).map { String(reflecting: $0) } ?? error.localizedDescription
    }

    // MARK: - Control

    /// Cancels through a second connection, and only a backend that is
    /// running one of this connection's statements
    /// (`cancelStatement(pid:statements:)`).
    public nonisolated func cancelCurrentQuery() { cancel(nil) }

    /// Cancels the statement with `id`, or whatever runs.
    private nonisolated func cancel(_ id: UUID?) {
        guard let target = cancelBox.startCancel(of: id) else { return }
        let cancelBox = cancelBox
        Task {
            guard let companion = try? await Self.makeRawConnection(cancelBox.config) else {
                cancelBox.cancelFinished(for: target.statements)
                return
            }
            if let cancel = cancelBox.sendCancel(for: target.statements) {
                // The statements wait for the answer, which a server that has
                // gone silent never gives.
                let silence = Task {
                    try await Task.sleep(for: Self.cancelAnswerLimit)
                    cancelBox.cancelAnswered(cancel.id)
                    try await companion.close()
                }
                let query = Self.cancelStatement(pid: target.pid, statements: cancel.texts)
                if let rows = try? await companion.query(query, logger: Self.logger) {
                    do { for try await _ in rows {} } catch {}
                }
                silence.cancel()
                cancelBox.cancelAnswered(cancel.id)
            }
            cancelBox.cancelFinished(for: target.statements)
            try? await companion.close()
        }
    }

    private static let cancelAnswerLimit = Duration.seconds(10)

    /// `pg_cancel_backend(pid)` for a backend whose running statement is one
    /// of `statements`. Behind a pooler in transaction mode, a statement
    /// outside a transaction can run on any server backend, and the one this
    /// connection read at connect may be running another client's statement
    /// by the time a cancel is sent (https://www.pgbouncer.org/features.html);
    /// an unguarded cancel stops that client's statement (observed against
    /// PostgreSQL 16.15 with the cancel pointed at another session's
    /// backend). `pg_stat_activity.query` holds the text of the backend's
    /// running statement, cut at `track_activity_query_size` bytes
    /// (https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ACTIVITY-VIEW),
    /// so a statement matches when its text starts with that column. A
    /// backend with `track_activities` off reports its state as `disabled`
    /// and no statement, so it is cancelled by its process ID alone, as
    /// before; otherwise Stop would never stop a statement there.
    static func cancelStatement(pid: Int32, statements: [String]) -> PostgresQuery {
        var binds = PostgresBindings(capacity: 2)
        binds.append(pid)
        binds.append(statements)
        return PostgresQuery(
            unsafeSQL: """
                SELECT pg_cancel_backend(pid) FROM pg_stat_activity
                WHERE pid = $1 AND (state = 'disabled' OR (
                  state = 'active' AND length(query) > 0
                  AND EXISTS (SELECT 1 FROM unnest($2::text[]) AS running(statement)
                              WHERE left(running.statement, length(query)) = query)))
                """,
            binds: binds
        )
    }

 /// Postgres cannot switch databases on the same connection → reconnect.
    public func setDatabase(_ name: String) async throws {
        let newConfig = config.withDatabase(name)
        let newConnection = try await Self.makeRawConnection(newConfig)
        try? await connection.close()
        connection = newConnection
        endWaitsWhenClosed()
        config = newConfig
        holdsTransaction = false
        await refreshBackendPID()
    }

    public nonisolated var introspector: any Introspector {
        PostgresIntrospector(connection: self)
    }

    public func ping() async -> Bool {
        guard !isClosed else { return false }
        do {
            _ = try await send("SELECT 1")
            return true
        } catch {
            return false
        }
    }

    /// How long a close waits for the cancels on their way, as the MySQL
    /// driver does.
    private static let closeWaitsForCancel = Duration.seconds(5)

    /// The server runs a statement on after its connection has closed: it
    /// notices only when it has something to send
    /// (https://www.postgresql.org/docs/current/runtime-config-connection.html#GUC-CLIENT-CONNECTION-CHECK-INTERVAL).
    /// So a cancel that was asked for has to arrive first; once the app has
    /// ended, or the tunnel the cancel goes through is closed, it no longer
    /// can.
    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        endWaits(with: .notConnected)
        await cancelBox.cancelsSettled(within: Self.closeWaitsForCancel)
        cancelBox.markClosed()
        try? await connection.close()
    }

    // MARK: - Internal query for introspection

    func queryAll(_ sql: String) async throws -> [[BerryValue]] {
        guard !isClosed else { throw DriverError.notConnected }
        do {
            return try await inTurn {
                try await recorded(sql) {
                    let rows = try await send(PostgresQuery(unsafeSQL: sql))
                    var result: [[BerryValue]] = []
                    for try await row in rows {
                        result.append(Array(row).map { Self.berryValue(from: $0) })
                    }
                    return result
                }
            }
        } catch {
            throw Self.mapError(error)
        }
    }

    // MARK: - Catalog read scopes

    /// Bounds the statements of every later catalog read scope: a scope runs
    /// as one read-only transaction that sets `statement_timeout` with SET
    /// LOCAL, which bounds each statement in it
    /// (https://www.postgresql.org/docs/current/runtime-config-client.html#GUC-STATEMENT-TIMEOUT)
    /// and ends with the transaction
    /// (https://www.postgresql.org/docs/current/sql-set.html), so nothing
    /// stays on a server session that a pooler in transaction mode hands to
    /// another client. Verified against PostgreSQL 16.15
    /// (postgres:16-alpine): a statement is cancelled at the timeout and the
    /// session's `statement_timeout` reads 0 after the scope. A scope costs
    /// three round trips besides its statements, BEGIN, SET LOCAL and COMMIT:
    /// PostgresNIO sends every statement with the extended query protocol,
    /// which carries one statement per message
    /// (https://www.postgresql.org/docs/current/protocol-flow.html#PROTOCOL-FLOW-EXT-QUERY).
    /// A pass and a statistics refresh, the metadata connection's only
    /// readers, each read in one scope; a statement outside every scope runs
    /// unbounded, in its turn.
    ///
    /// A pass keeps its transaction open while it writes the store between
    /// two reads. A server whose `idle_in_transaction_session_timeout` is
    /// shorter than such a gap ends the session
    /// (https://www.postgresql.org/docs/current/runtime-config-client.html#GUC-IDLE-IN-TRANSACTION-SESSION-TIMEOUT),
    /// as a pooler's limit on idle transactions can; the pass then fails as a
    /// connection failure, its connection is dropped, and the next pass
    /// resumes from the rows already written.
    public func boundEachStatement(by timeout: Duration) async -> Bool {
        statementTimeout = timeout
        return true
    }

    /// Opens a scope on a bounded connection once the connection's turn is
    /// free, and nil on any other. A server that refuses BEGIN or SET LOCAL
    /// also gets nil, after a rollback, and the reads run unscoped and
    /// unbounded: PgBouncer in statement pooling mode refuses a transaction of
    /// more than one statement (https://www.pgbouncer.org/features.html), and
    /// the bound is a safeguard, not a requirement.
    ///
    /// Inside another scope it sets a savepoint, since waiting for the
    /// connection's turn would never end there. It waits for the turn of that
    /// scope: in the savepoint of a sibling, a statement that is refused or a
    /// SET LOCAL would reach both. That wait throws when the task is cancelled
    /// or the connection is gone. Nil when the server refuses the savepoint.
    public func beginCatalogReads() async throws -> CatalogReadScope? {
        guard let timeout = statementTimeout, !isClosed else { return nil }
        if let outer = scopeOfTask {
            try await outer.turn.takeWhileWanted()
            do {
                try await command("SAVEPOINT \(Self.savepoint(openScopes.count + 1))")
            } catch {
                outer.turn.give()
                return nil
            }
            // Ended meanwhile, which only a task that outlives it can see.
            guard openScopes.last?.scope == outer.scope else { return nil }
            return open()
        }
        await turn.take()
        let milliseconds = timeout.components.seconds * 1_000 + timeout.components.attoseconds / 1_000_000_000_000_000
        do {
            try await command("BEGIN READ ONLY")
            try await command("SET LOCAL statement_timeout = '\(milliseconds)ms'")
        } catch {
            await finishTransaction(commit: false)
            turn.give()
            return nil
        }
        return open()
    }

    private func open() -> CatalogReadScope {
        let opened = OpenScope()
        openScopes.append(opened)
        // It can have closed just before, when nothing waited here yet.
        if connection.isClosed { opened.turn.endWaits(with: Self.connectionClosed) }
        return opened.scope
    }

    /// The open scope that the current task reads in.
    private var scopeOfTask: OpenScope? {
        guard let current = CatalogReadScope.current else { return nil }
        return openScopes.first { $0.scope == current }
    }

    /// Ends every wait inside a scope once the server or the network has
    /// closed the present connection. What has the turn there can be busy with
    /// something else than a statement, and would not notice.
    private func endWaitsWhenClosed() {
        let watched = ObjectIdentifier(connection)
        connection.closeFuture.whenComplete { [weak self] _ in
            Task { [weak self] in await self?.endWaits(ofClosed: watched) }
        }
    }

    private func endWaits(ofClosed closed: ObjectIdentifier) {
        // `setDatabase(_:)` has another one by then.
        if closed == ObjectIdentifier(connection) { endWaits(with: Self.connectionClosed) }
    }

    private func endWaits(with error: DriverError) {
        for scope in openScopes { scope.turn.endWaits(with: error) }
    }

    private static let connectionClosed = DriverError.connectionLost("PostgreSQL connection closed")

    /// Ends the scope's transaction and gives the turn back. A read-only
    /// transaction has nothing to lose, so a failed COMMIT is not reported;
    /// a failed statement left the transaction aborted, and its ROLLBACK
    /// ends it.
    ///
    /// A scope inside another is always rolled back to its savepoint. That
    /// makes a transaction usable again after a failed statement, and takes
    /// back a SET LOCAL as the end of a transaction does
    /// (https://www.postgresql.org/docs/current/sql-set.html), so the search
    /// path that one read empties is not that of the next.
    public func endCatalogReads(_ scope: CatalogReadScope, commit: Bool) async {
        guard let place = openScopes.firstIndex(where: { $0.scope == scope }) else { return }
        let outer = place > 0 ? openScopes[place - 1] : nil
        // Left by a task that outlives the scope. Nobody gives it the turn.
        for ended in openScopes[place...] { ended.turn.endWaits(with: .cancelled) }
        openScopes.removeSubrange(place...)
        if let outer {
            let savepoint = Self.savepoint(place + 1)
            try? await command("ROLLBACK TO SAVEPOINT \(savepoint)")
            try? await command("RELEASE SAVEPOINT \(savepoint)")
            outer.turn.give()
            return
        }
        await finishTransaction(commit: commit)
        turn.give()
    }

    private static func savepoint(_ depth: Int) -> String { "berrydb_reads_\(depth)" }

    /// Also sent when the scope's task was cancelled: PostgresNIO 1.33.0
    /// still sends a statement from a cancelled task, and the session was
    /// observed idle, outside any transaction, after a cancelled scope ended.
    private func finishTransaction(commit: Bool) async {
        try? await command(commit ? "COMMIT" : "ROLLBACK")
    }

    /// `body` once the turn of the scope that the task reads in is free, and
    /// outside every scope that of the connection. PostgresNIO would queue a
    /// statement as well, but one that waits there cannot be taken back.
    private func inTurn<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        if let scope = scopeOfTask {
            try await scope.turn.takeWhileWanted()
            defer { scope.turn.give() }
            return try await body()
        }
        await turn.take()
        defer { turn.give() }
        return try await body()
    }

    private func send(_ query: PostgresQuery) async throws -> PostgresRowSequence {
        try requireOpenConnection()
        try StatementText.handOver(query.sql)
        return try await connection.query(query, logger: Self.logger)
    }

    /// Fails with `.connectionLost` once PostgresNIO has seen the connection
    /// close, before a statement is sent on it. PostgresNIO 1.33.0's
    /// `PostgresConnection.query` writes the query to the channel without a
    /// promise of its own; on a closed channel NIO drops that write and the
    /// query's promise is never completed, so the statement would wait
    /// forever. Observed against PostgreSQL 16.15: after
    /// `pg_terminate_backend` of the connection's backend, every later
    /// statement and `ping()` waited. A close that lands between this check
    /// and the write is not covered: that statement still waits.
    private func requireOpenConnection() throws {
        guard !connection.isClosed else { throw Self.connectionClosed }
    }

    private func command(_ sql: String) async throws {
        for try await _ in try await send(PostgresQuery(unsafeSQL: sql)) {}
    }
}

// MARK: - Asking for the transaction state

extension PostgresDriverConnection: TransactionStateProbing {
    /// Sets a savepoint, which the server refuses outside a transaction and
    /// in one that has failed, with a SQLSTATE for each. The message would
    /// not tell them apart: the server writes it in the language of its
    /// `lc_messages`. A savepoint that was set is released again.
    public func probeTransactionState() async -> ServerTransactionState {
        guard !isClosed else { return .unknown }
        let state = try? await inTurn { () -> ServerTransactionState in
            do {
                try await command("SAVEPOINT berrydb_state")
                try await command("RELEASE SAVEPOINT berrydb_state")
                return .open
            } catch let error as PSQLError {
                return Self.transactionState(savepointRefusedWith: error.serverInfo?[.sqlState])
            }
        }
        return state ?? .unknown
    }

    /// 25P01 is `no_active_sql_transaction` and 25P02
    /// `in_failed_sql_transaction`
    /// (https://www.postgresql.org/docs/current/errcodes-appendix.html).
    static func transactionState(savepointRefusedWith sqlState: String?) -> ServerTransactionState {
        switch sqlState {
        case "25P01": .none
        case "25P02": .open
        default: .unknown
        }
    }
}

// MARK: - Read-only mode of the whole connection

extension PostgresDriverConnection {
    /// `body`, which sends `sql`, inside a read-only transaction when the
    /// connection is in read-only mode: the user's own while one is open, and
    /// otherwise one around this statement alone. The mode is never set for
    /// the session, because a pooler in transaction mode would hand such a
    /// session on to other clients (https://www.pgbouncer.org/features.html).
    ///
    /// Inside a read-only transaction the server refuses writes to tables,
    /// also from a function
    /// (https://www.postgresql.org/docs/current/sql-set-transaction.html).
    private func inReadOnlyMode<T: Sendable>(_ sql: String, _ body: () async throws -> T) async throws -> T {
        // Before a transaction is opened or taken to be over.
        try StatementText.requireWhole(sql)
        // The transaction of a catalog read scope is read-only already.
        guard config.isReadOnly, openScopes.isEmpty else { return try await body() }
        if let boundary = TransactionDialect.postgres.boundary(sql) {
            holdsTransaction = false
            let result = try await body()
            guard boundary == .opens else { return result }
            try await makeTransactionReadOnly()
            holdsTransaction = true
            return result
        }
        guard !holdsTransaction, !TransactionDialect.postgres.isTransactionControl(sql) else { return try await body() }
        do {
            try await command("BEGIN READ ONLY")
        } catch {
            throw DriverError.readOnlySetupFailure(Self.mapError(error))
        }
        do {
            let result = try await body()
            // A setting changed by the statement lasts only once this went
            // through.
            try await command("COMMIT")
            return result
        } catch {
            await finishTransaction(commit: false)
            throw error
        }
    }

    /// Makes the transaction the user has just opened read-only. Sent as a
    /// query, not as SET, it also fixes the mode: after the first query the
    /// server refuses to go back to read-write
    /// (https://www.postgresql.org/docs/current/sql-set-transaction.html).
    /// It refuses a change of the isolation level from then on as well, so
    /// the level has to be part of the BEGIN.
    private func makeTransactionReadOnly() async throws {
        do {
            let mode = try await firstText("SELECT set_config('transaction_read_only', 'on', true)")
            guard mode == "on" else {
                throw DriverError.readOnlyUnavailable("transaction_read_only reads \(mode ?? "nothing") after it was set")
            }
        } catch {
            await finishTransaction(commit: false)
            throw DriverError.readOnlySetupFailure(Self.mapError(error))
        }
    }
}

// MARK: - Read-only statements

extension PostgresDriverConnection: ReadOnlyExecuting {
    /// Opens one read-only transaction and reads the mode back, so a proxy
    /// that accepts BEGIN READ ONLY without honouring it fails here instead
    /// of on a write. PgBouncer in statement pooling mode refuses the BEGIN
    /// (https://www.pgbouncer.org/features.html).
    public func prepareReadOnly() async throws {
        guard !isClosed else { throw DriverError.notConnected }
        await turn.take()
        defer { turn.give() }
        let mode: String?
        do {
            try await command("BEGIN READ ONLY")
            mode = try await firstText("SHOW transaction_read_only")
        } catch {
            await finishTransaction(commit: false)
            throw DriverError.readOnlySetupFailure(Self.mapError(error))
        }
        await finishTransaction(commit: false)
        guard mode == "on" else {
            throw DriverError.readOnlyUnavailable("transaction_read_only reads \(mode ?? "nothing") inside BEGIN READ ONLY")
        }
    }

    public nonisolated func executeReadOnly(_ sql: String, timeout: Duration) -> AsyncThrowingStream<ResultEvent, Error> {
        executeReadOnly(sql, parameters: [], timeout: timeout)
    }

    public nonisolated func executeReadOnly(
        _ sql: String, parameters: [SQLParameter], timeout: Duration
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        StatementTurn.stream(stop: { self.cancel($0.id) }) {
            await self.runReadOnly(sql, parameters: parameters, timeout: timeout, statement: $0, continuation: $1)
        }
    }

    /// What runs before each read-only statement: BEGIN READ ONLY, then one
    /// SELECT that sets the bounds for the transaction alone and reads the
    /// backend it runs on. `set_config` with `is_local` true is SET LOCAL
    /// (https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-SET),
    /// which ends with the transaction, so nothing stays on a server session
    /// a pooler hands on (https://www.postgresql.org/docs/current/sql-set.html).
    /// `statement_timeout` bounds the statement on the server as well as on
    /// the client, and a value of 0 would turn the bound off
    /// (https://www.postgresql.org/docs/current/runtime-config-client.html#GUC-STATEMENT-TIMEOUT),
    /// so it never drops below 1 ms. `lock_timeout` keeps a read from
    /// queueing behind the user's uncommitted DDL, and other sessions behind
    /// the read (https://www.postgresql.org/docs/current/runtime-config-client.html#GUC-LOCK-TIMEOUT).
    /// The backend is read inside the transaction because a pooler in
    /// transaction mode keeps it for this connection until the transaction
    /// ends, so a cancel sent while the statement runs reaches the statement.
    static func readOnlyPreamble(timeout: Duration) -> [String] {
        let milliseconds = max(1, timeout.components.seconds * 1_000 + timeout.components.attoseconds / 1_000_000_000_000_000)
        return [
            "BEGIN READ ONLY",
            "SELECT set_config('statement_timeout', '\(milliseconds)ms', true), set_config('lock_timeout', '5s', true), pg_backend_pid()",
        ]
    }

    /// `application_name` lists the connection in `pg_stat_activity`;
    /// PgBouncer tracks it for each client itself
    /// (https://www.pgbouncer.org/config.html#track_extra_parameters), so a
    /// pooler neither refuses nor drops it.
    static func startupParameters(for config: ConnectionConfig) -> [(String, String)] {
        guard let name = config.applicationName else { return [] }
        return [("application_name", name)]
    }

    /// A text the allowlist refuses (`ReadOnlyAllowlist.postgres`), such as
    /// a DO block or a CALL, ends the call before the turn. BEGIN, the
    /// bounds, the statement and COMMIT run in one turn, so no other
    /// statement on this connection lands inside the transaction. A refused
    /// BEGIN or SET LOCAL, or a cancel during them, ends the call before the
    /// statement runs.
    private func runReadOnly(
        _ sql: String, parameters: [SQLParameter], timeout: Duration, statement: StatementTurn,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        if let refusal = ReadOnlyAllowlist.postgres.refusal(of: sql) {
            continuation.finish(throwing: refusal)
            return
        }
        guard !isClosed else {
            continuation.finish(throwing: DriverError.notConnected)
            return
        }
        // The scope has the turn until it ends, and it would wait for this
        // statement.
        guard scopeOfTask == nil else {
            continuation.finish(throwing: DriverError.unsupported("A read-only statement needs a transaction of its own, and catalog reads have one open."))
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        await turn.take()
        defer { turn.give() }
        guard statement.begin() else {
            continuation.finish(throwing: DriverError.cancelled)
            return
        }
        defer { statement.end() }
        defer { cancelBox.transactionPID = nil }
        do {
            try await beginReadOnly(timeout: timeout)
        } catch {
            await finishTransaction(commit: false)
            continuation.finish(throwing: DriverError.readOnlySetupFailure(Self.mapError(error)))
            return
        }
        await afterReadOnlyPreamble?()
        // A cancel sent while the preamble ran can land between two of its
        // commands, on a backend with nothing running, and is lost there;
        // the statement then ran to its end (verified against PostgreSQL
        // 16.15). The statement's turn still knows of it.
        guard !statement.isCancelled else {
            await finishTransaction(commit: false)
            continuation.finish(throwing: DriverError.cancelled)
            return
        }
        do {
            if parameters.isEmpty, sql.hasPrefix(PostgresDialect.genericPlan) {
                try await recorded(sql, of: statement, limit: timeout) {
                    try await streamGenericPlan(
                        of: String(sql.dropFirst(PostgresDialect.genericPlan.count)), as: statement.id, into: continuation
                    )
                }
            } else {
                let read = StatementRead(
                    sql: sql, parameters: parameters, statement: statement, limit: timeout, continuation: continuation
                )
                if let refusal = try await stream(read) {
                    // The refusal ended the transaction.
                    await finishTransaction(commit: false)
                    try await beginReadOnly(timeout: timeout)
                    if let again = try await stream(read, askingFirst: true, after: refusal) { throw again }
                }
            }
            await finishTransaction(commit: true)
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: clock.now - started)))
            continuation.finish()
        } catch {
            await finishTransaction(commit: false)
            continuation.finish(throwing: Self.mapError(error))
        }
    }

    private func beginReadOnly(timeout: Duration) async throws {
        let preamble = Self.readOnlyPreamble(timeout: timeout)
        try await command(preamble[0])
        cancelBox.transactionPID = try await lastInt32(preamble[1])
    }

    /// The plan of `statement`, whose placeholders have no values.
    ///
    /// Not with `EXPLAIN (GENERIC_PLAN)`: PostgresNIO sends every text with
    /// the extended protocol, where the server wants a value for each
    /// placeholder of it, and then plans with that value in place of the
    /// placeholder (verified against PostgreSQL 16.15). The plan of a prepared
    /// statement under `force_generic_plan` does without
    /// (https://www.postgresql.org/docs/current/runtime-config-query.html#GUC-PLAN-CACHE-MODE).
    /// EXPLAIN without ANALYZE does not run the statement. The planner works
    /// out functions marked immutable or stable, as with every EXPLAIN, which
    /// the read-only transaction and its time limit cover.
    private func streamGenericPlan(
        of statement: String, as id: UUID, into continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async throws {
        // A cancel finds a statement by the text the server runs.
        func noted(_ sql: String) throws -> String {
            guard cancelBox.goesOn(as: sql, id) else { throw DriverError.cancelled }
            return sql
        }
        // Of one use. It outlives the transaction, also one that is rolled
        // back, so each way out removes it.
        let name = "berrydb_plan_" + UUID().uuidString.prefix(8).lowercased()
        try await command("SET LOCAL plan_cache_mode = force_generic_plan")
        try await command("SAVEPOINT \(name)")
        do {
            try await command(noted("PREPARE \(name) AS \(statement)"))
            // The protocol counts parameters in 16 bits
            // (https://www.postgresql.org/docs/current/protocol-message-formats.html).
            let count = try await min(65_535, lastInt32("SELECT cardinality(parameter_types) FROM pg_prepared_statements WHERE name = '\(name)'") ?? 0)
            let values = count > 0 ? "(\(Array(repeating: "NULL", count: Int(count)).joined(separator: ", ")))" : ""
            var hasRows = false
            _ = try await streamRows(
                noted("EXPLAIN (VERBOSE, FORMAT JSON) EXECUTE \(name)\(values)"), parameters: [], columns: nil,
                into: continuation, hasHandedOnRows: &hasRows
            )
        } catch {
            try? await deallocate(name)
            throw error
        }
        try await deallocate(name)
    }

    /// Removes the prepared statement `name`, made after a savepoint of the
    /// same name. Within the transaction, as a pooler can give the next one
    /// another backend. A cancel meant for the statement can hit this in its
    /// place, once. The connection is closed when the statement cannot be
    /// removed, and the error tells its pool not to hand it out again.
    private func deallocate(_ name: String) async throws {
        for _ in 0..<2 {
            do {
                // The server takes nothing else in a transaction that failed.
                try await command("ROLLBACK TO SAVEPOINT \(name)")
                try await command("DEALLOCATE \(name)")
                return
            } catch let error as PSQLError where error.serverInfo?[.sqlState] == "26000" {
                // PREPARE was refused, so there is none.
                return
            } catch {}
        }
        await close()
        throw DriverError.connectionLost("PostgreSQL connection closed")
    }

    func holdAfterReadOnlyPreamble(_ hold: @escaping @Sendable () async -> Void) {
        afterReadOnlyPreamble = hold
    }

    /// The last column of the first row of `sql`, read as a 32-bit integer.
    private func lastInt32(_ sql: String) async throws -> Int32? {
        var value: Int32?
        for try await row in try await send(PostgresQuery(unsafeSQL: sql)) {
            if value == nil, let cell = Array(row).last {
                value = try cell.decode(Int32.self)
            }
        }
        return value
    }

    private func firstText(_ sql: String) async throws -> String? {
        var first: String?
        for try await row in try await send(PostgresQuery(unsafeSQL: sql)) {
            if first == nil, case .text(let text)? = Array(row).first.map({ Self.berryValue(from: $0) }) {
                first = text
            }
        }
        return first
    }
}
