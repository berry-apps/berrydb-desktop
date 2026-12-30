import BerryDriverKit
import BerryTunnel
import Foundation
import os

/// One logical connection, which outlives the physical one: when an SSH
/// tunnel drops, `ConnectionManager.reopen(_:)` gives every copy of this
/// value the new connection.
public struct Session: ProtectedSession, Sendable, Identifiable {
    public let id: UUID
    /// Saved profile this session was opened from (nil for quick-open) —
 /// used by history and snapshots.
    public let profileID: UUID?
    package let liveProtection: LiveProtection
    public let config: ConnectionConfig
    let live: OSAllocatedUnfairLock<LiveConnection>
    public var connection: any DriverConnection { live.withLock { $0.connection } }
    public let capabilities: Capabilities
    public let dialect: any SQLDialect
    public let driverDisplayName: String
 /// Non-nil when the connection runs through an SSH tunnel;
 /// closed together with the session.
    public let tunnel: SSHTunnel?
 /// Whether statements run in this session are logged to history
    /// off when the profile disables it.
    public let recordHistory: Bool
    /// The database the connection was in once it had opened.
    public internal(set) var openedIn = StatementDatabase.unknown
    /// The database statements and catalog reads of this value are for; nil
    /// takes the current one. On a mismatch they fail with
    /// `DriverError.databaseChanged` and are not sent.
    public private(set) var requiredDatabase: String?
    /// Called, from any thread, after such a refusal.
    public var onDatabaseChanged: (@Sendable () -> Void)?
    /// One for the connection: every copy of this value shares it.
    public let gate = SessionGate()
    /// One for the connection, like `gate`.
    public let serverVersion = ServerVersion()

    /// `isProduction` stands for a `protection` with that label and nothing
    /// else.
    init(
        id: UUID, profileID: UUID?, isProduction: Bool = false, protection: ConnectionProtection? = nil,
        config: ConnectionConfig, connection: any DriverConnection, capabilities: Capabilities,
        dialect: any SQLDialect, driverDisplayName: String, tunnel: SSHTunnel?, recordHistory: Bool
    ) {
        self.id = id
        self.profileID = profileID
        liveProtection = LiveProtection(protection ?? ConnectionProtection(isProduction: isProduction))
        self.config = config
        live = OSAllocatedUnfairLock(
            initialState: LiveConnection(connection: connection, isReadOnly: config.isReadOnly))
        self.capabilities = capabilities
        self.dialect = dialect
        self.driverDisplayName = driverDisplayName
        self.tunnel = tunnel
        self.recordHistory = recordHistory
    }

    /// This session bound to `database`, or as it is when nil.
    public func requiring(database: String?) -> Session {
        guard let database else { return self }
        var bound = self
        bound.requiredDatabase = database
        return bound
    }

    /// This session taking any current database, for statements that name no
    /// object, such as those that end a transaction.
    var unbound: Session {
        var session = self
        session.requiredDatabase = nil
        return session
    }

    var introspector: any Introspector {
        guard let requiredDatabase, let switching = connection as? any DatabaseSwitching else {
            return connection.introspector
        }
        return switching.introspector(in: requiredDatabase)
    }

    /// Whether the driver reads the rules of a table: keys, checks, indexes.
    public var readsTableRules: Bool { introspector is any TableRulesReading }

    public var displayName: String { config.name }

    /// The endpoint the session's driver dialed. `config` keeps the profile's
    /// own host and port, which on an SSH profile is often reachable only
    /// from the bastion, so anything else that connects for this session
    /// starts from this value. It asks for read-only mode also when that was
    /// turned on after the session had connected.
    public var effectiveConfig: ConnectionConfig {
        var dialed = knownConfig
        dialed.isReadOnly = config.isReadOnly || protection.isReadOnly
        return dialed.throughTunnel(localPort: tunnel?.localPort, socketPath: tunnel?.localSocketPath)
    }

    /// `config` with what the server is known as by now.
    private var knownConfig: ConnectionConfig {
        live.withLock { $0.server }.map { config.recognised(as: $0) } ?? config
    }

    /// Whether the driver was told to open the present connection in
    /// read-only mode.
    package var isConnectedReadOnly: Bool { live.withLock { $0.isReadOnly } }

    /// Arguments and environment for a client tool that works on this
    /// session's database: it dials the session's tunnel when there is one,
    /// through a port opened for this run, and verifies the server as the
    /// driver does. The caller runs the tool and then calls
    /// `removeTemporaryFiles()` on the result. `mysqlClient` is the result of
    /// `ApprovedToolRun.mysqlClient()` for `.mysql` and nil for the other
    /// tools; it has no default so that a `.mysql` caller cannot leave it out
    /// by accident. `database` is that of the `ApprovedToolRun`, for
    /// `.mysql`: the connection can have left the profile's, which nil stands
    /// for.
    public func cliInvocation(
        for executable: CLIExecutable,
        fileURL: URL,
        mysqlClient: MySQLClientFlavor?,
        database: StatementDatabase? = nil,
        inheritedEnvironment: [String: String],
        clean: Bool = false,
        skipOwnershipAndPrivileges: Bool = false,
        scriptOptions: CLIScriptOptions = CLIScriptOptions()
    ) throws -> CLIInvocation {
        try cliInvocation(
            for: executable,
            fileURL: fileURL,
            mysqlClient: mysqlClient,
            database: database,
            inheritedEnvironment: inheritedEnvironment,
            clean: clean,
            skipOwnershipAndPrivileges: skipOwnershipAndPrivileges,
            scriptOptions: scriptOptions,
            systemTrustRoots: { try KeychainTrustRoots.writePEMFile(in: FileManager.default.temporaryDirectory) }
        )
    }

    /// `systemTrustRoots` writes the roots a verifying profile without a CA
    /// file checks against. Tests pass a fixture so that they never read the
    /// keychain or trust settings of the machine running them.
    /// `passwordDirectory` is where the file holding the profile's password
    /// is written, for a profile that has one; tests pass a directory of
    /// their own to look at what was written.
    func cliInvocation(
        for executable: CLIExecutable,
        fileURL: URL,
        mysqlClient: MySQLClientFlavor?,
        database: StatementDatabase? = nil,
        inheritedEnvironment: [String: String],
        clean: Bool = false,
        skipOwnershipAndPrivileges: Bool = false,
        scriptOptions: CLIScriptOptions = CLIScriptOptions(),
        systemTrustRoots: () throws -> URL,
        passwordDirectory: URL = ClientPasswordFile.directory
    ) throws -> CLIInvocation {
        let tunnelPort = try tunnel?.openToolPort()
        var invocation = try SQLCLIImporter.invocation(
            for: executable,
            fileURL: fileURL,
            config: knownConfig,
            database: executable == .mysql ? database : nil,
            mysqlClient: mysqlClient,
            tunnelLocalPort: tunnelPort?.port,
            inheritedEnvironment: inheritedEnvironment,
            clean: clean,
            skipOwnershipAndPrivileges: skipOwnershipAndPrivileges,
            scriptOptions: scriptOptions,
            systemTrustRoots: systemTrustRoots,
            passwordFile: { try $0.write(in: passwordDirectory) }
        )
        invocation.tunnelPort = tunnelPort
        return invocation
    }
}

extension ConnectionConfig {
    /// Copy of this config that dials the local end of an SSH tunnel, or this
    /// config unchanged when there is no tunnel. Client tools get no
    /// `socketPath` and dial the port.
    func throughTunnel(localPort: Int?, socketPath: String? = nil) -> ConnectionConfig {
        guard let localPort else { return self }
        return replacingEndpoint(host: "127.0.0.1", port: localPort, socketPath: socketPath)
    }

    /// Opens the profile's SSH tunnel, if it has one, and returns the
    /// endpoint a driver dials with it. `knownHosts` nil is the app's store.
    /// `isAttended` is false for work without a window, which never accepts a
    /// server nobody has agreed to, whatever the profile says. `typed` is
    /// what the person answered to `SSHSecretNeeded`, and asks them what the
    /// server wants to know.
    package func openingTunnel(
        knownHosts: KnownHostsStore? = nil, isAttended: Bool = true, typed: SSHTypedSecrets = SSHTypedSecrets(),
        progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> (ConnectionConfig, SSHTunnel?) {
        guard let ssh else { return (self, nil) }
        guard let host else { throw DriverError.connectionFailed("Missing host") }
        let tunnel = try await SSHTunnel.open(
            ssh, targetHost: host, targetPort: port ?? driver.defaultPort, knownHosts: knownHosts ?? .standard(),
            isAttended: isAttended, needsPort: needsTunnelPort, typed: typed, progress: progress
        )
        return (throughTunnel(localPort: tunnel.localPort, socketPath: tunnel.localSocketPath), tunnel)
    }

    /// What `connect` returns for this config. Where the certificate must
    /// name the host, the driver gets a socket that leads to it
    /// (`DirectSocket`). Every connect of PostgreSQL, MySQL and Redis goes
    /// through here; the other drivers do not use SwiftNIO SSL.
    package func connecting<Connection: Sendable>(
        _ connect: @Sendable (ConnectionConfig) async throws -> Connection
    ) async throws -> Connection {
        guard needsSocketWithoutAddress, let host else {
            do {
                return try await connect(self)
            } catch {
                throw explainingCertificateName(error)
            }
        }
        let socket = try await DirectSocket.to(host: host, port: port ?? driver.defaultPort)
        let start = ContinuousClock.now
        do {
            return try await connect(dialing(socketPath: socket.path))
        } catch {
            throw explainingCertificateName(socket.reason(for: error, since: start))
        }
    }
}

/// Per-step outcome of a connection test. `steps` holds every stage
/// that was attempted, in order; `errorMessage` is nil on full success.
public struct ConnectionTestReport: Sendable, Equatable {
    public enum Step: String, Sendable, CaseIterable {
        case tunnel
        case connect
        case ping
    }

    public struct StepResult: Sendable, Equatable, Identifiable {
        public let step: Step
        public let passed: Bool
        public let seconds: Double
        public var id: String { step.rawValue }

        public init(step: Step, passed: Bool, seconds: Double) {
            self.step = step
            self.passed = passed
            self.seconds = seconds
        }
    }

    public let steps: [StepResult]
    public let errorMessage: String?
    /// The SSH server's key, when the test ended because of it.
    public let hostKey: SSHHostKeyQuestion?
    /// The password or passphrase the test ended for.
    public let sshSecret: SSHSecretNeeded?
    /// Set where the test ended over what an SSH server asked.
    public let sshQuestion: SSHQuestionError?
    /// What the test ended with to ask about the server.
    public let server: ServerQuestion?
    /// What to remember of the server.
    public var knownServer: KnownServer?

    public var succeeded: Bool { errorMessage == nil }

    public init(steps: [StepResult], errorMessage: String?) {
        self.steps = steps
        self.errorMessage = errorMessage
        hostKey = nil
        sshSecret = nil
        sshQuestion = nil
        server = nil
    }

    public init(steps: [StepResult], error: any Error) {
        self.steps = steps
        server = error as? ServerQuestion
        errorMessage = server?.refusal ?? error.localizedDescription
        hostKey = SSHHostKeyQuestion(error: error)
        sshSecret = error as? SSHSecretNeeded
        sshQuestion = error as? SSHQuestionError
    }
}

/// Opens, tests and closes connections, and gives a session whose SSH tunnel
/// came back a new one (`reopen(_:)`).
public actor ConnectionManager {
    public static let shared = ConnectionManager()

    var sessions: [UUID: Session] = [:]
    /// Where SSH host keys are trusted on first use; nil is the app's own
    /// `known_hosts`, looked up when a tunnel opens.
    private let knownHosts: KnownHostsStore?
    let driverType: @Sendable (DriverID) -> (any DatabaseDriver.Type)?
    let ownSessions: OwnServerSessions

    public init(knownHosts: KnownHostsStore? = nil) {
        self.init(knownHosts: knownHosts, driverType: DriverRegistry.driverType)
    }

    /// Takes the driver lookup so a test can supply a scripted driver without
    /// replacing a driver in the process-wide registry, and the registry of
    /// the app's own sessions so a test can read what was registered.
    init(
        knownHosts: KnownHostsStore? = nil, ownSessions: OwnServerSessions = .shared,
        driverType: @escaping @Sendable (DriverID) -> (any DatabaseDriver.Type)?
    ) {
        self.knownHosts = knownHosts
        self.ownSessions = ownSessions
        self.driverType = driverType
    }

 /// Test connection: tunnel (if any) → connect → ping → close;
    /// reports the first failing step through the thrown DriverError.
    public func test(_ config: ConnectionConfig) async throws {
        let report = await testReport(config)
        if let error = report.errorMessage {
            throw DriverError.connectionFailed(error)
        }
    }

 /// Test connection with a per-step breakdown. Runs the same
    /// tunnel → connect → ping sequence as `test`, but records the outcome and
    /// timing of each attempted step and stops at the first failure instead of
    /// throwing, so the UI can show exactly where a connection breaks.
    public func testReport(
        _ config: ConnectionConfig, typed: SSHTypedSecrets = SSHTypedSecrets()
    ) async -> ConnectionTestReport {
        guard let driverType = driverType(config.driver) else {
            return ConnectionTestReport(
                steps: [],
                errorMessage: "Driver \(config.driver.rawValue) is not registered"
            )
        }
        let clock = ContinuousClock()
        var steps: [ConnectionTestReport.StepResult] = []

        // 1. SSH tunnel — only when the connection is configured to use one.
        let effectiveConfig: ConnectionConfig
        let tunnel: SSHTunnel?
        if config.ssh != nil {
            let started = clock.now
            do {
                (effectiveConfig, tunnel) = try await config.openingTunnel(knownHosts: knownHosts, typed: typed)
                steps.append(.init(step: .tunnel, passed: true, seconds: Self.seconds(clock.now - started)))
            } catch {
                steps.append(.init(step: .tunnel, passed: false, seconds: Self.seconds(clock.now - started)))
                return ConnectionTestReport(steps: steps, error: error)
            }
        } else {
            (effectiveConfig, tunnel) = (config, nil)
        }

        // 2. Connect (TCP + TLS handshake + authentication, as one driver call).
        let connection: any DriverConnection
        let met: ConnectionConfig
        let connectStarted = clock.now
        do {
            // Not registered as one of the app's own sessions: it lives for
            // one ping and belongs to no session and no saved profile.
            let named = effectiveConfig.withApplicationName(Self.testApplicationName)
            (connection, met) = try await named.meetingServer { server in
                try await server.connecting { try await driverType.init().connect($0) }
            }
            steps.append(.init(step: .connect, passed: true, seconds: Self.seconds(clock.now - connectStarted)))
        } catch {
            steps.append(.init(step: .connect, passed: false, seconds: Self.seconds(clock.now - connectStarted)))
            return ConnectionTestReport(steps: steps, error: await tunnel.close(after: error))
        }

        // 3. Ping.
        let pingStarted = clock.now
        let alive = await connection.ping()
        steps.append(.init(step: .ping, passed: alive, seconds: Self.seconds(clock.now - pingStarted)))
        await connection.close()
        await tunnel?.close()
        var report = ConnectionTestReport(steps: steps, errorMessage: alive ? nil : "Connection opened but ping failed")
        report.knownServer = met.recognition?.known
        return report
    }

    private static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private static let testApplicationName = "BerryDB connection test"

    /// `role` is what the connection is for. It names the connection on the
    /// server and marks its session in a list of the server's sessions. The
    /// session's `config` keeps no name, because what else connects for the
    /// session starts from it.
    /// `isAttended` is false where nobody can answer a question about the
    /// server.
    /// `progress` hears the steps of opening the SSH tunnel that take long
    /// enough to show (`SSHTunnelProgress`).
    public func open(
        _ config: ConnectionConfig,
        profileID: UUID? = nil,
        isProduction: Bool = false,
        protection: ConnectionProtection? = nil,
        recordHistory: Bool = true,
        role: OwnSessionRole = .main,
        isAttended: Bool = true,
        typed: SSHTypedSecrets = SSHTypedSecrets(),
        progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> Session {
        guard let driverType = driverType(config.driver) else {
            throw DriverError.unsupported("Driver \(config.driver.rawValue) is not registered")
        }
        // The check before a statement is sent and the server's own mode are
        // both on or both off, whichever of the two the caller asked for.
        var protection = protection ?? ConnectionProtection(isProduction: isProduction)
        var config = config
        protection.isReadOnly = protection.isReadOnly || config.isReadOnly
        config.isReadOnly = protection.isReadOnly
        let (effectiveConfig, tunnel) = try await config.openingTunnel(
            knownHosts: knownHosts, isAttended: isAttended, typed: typed, progress: progress)

        let sessionID = UUID()
        let connection: any DriverConnection
        do {
            let met: ConnectionConfig
            (connection, met) = try await effectiveConfig.meetingServer(isAttended: isAttended) { [ownSessions] server in
                try await OwnConnection.open(
                    server, named: role.applicationName, role: role, sessionID: sessionID, profileID: profileID,
                    driver: driverType, ownSessions: ownSessions
                )
            }
            config = config.recognising(as: met)
        } catch {
            throw await tunnel.close(after: error)
        }

        var session = Session(
            id: sessionID,
            profileID: profileID,
            protection: protection,
            config: config,
            connection: connection,
            capabilities: driverType.capabilities,
            dialect: driverType.dialect,
            driverDisplayName: driverType.displayName,
            tunnel: tunnel,
            recordHistory: recordHistory
        )
        session.openedIn = .current(of: session)
        sessions[session.id] = session
        return session
    }

    /// The sessions opened and not yet closed.
    var openSessionCount: Int { sessions.count }

    public func close(_ sessionID: UUID) async {
        guard let session = sessions.removeValue(forKey: sessionID) else { return }
        await Self.close(session)
    }

    /// As `close(_:)`, but behind the work that was given to the session
    /// before. Closes at once when there is no connection to finish it on.
    public func closeWhenIdle(_ sessionID: UUID) async {
        guard let session = sessions[sessionID] else { return }
        let turn = try? await session.enter(.statement, alone: true, quietly: true)
        await close(sessionID)
        turn?.leave()
    }

    /// All at once, so that a server that does not answer holds back no other
    /// connection.
    public func closeAll() async {
        let open = sessions.values
        sessions = [:]
        await withTaskGroup(of: Void.self) { group in
            for session in open { group.addTask { await Self.close(session) } }
        }
    }

    /// The readings of its tables end first. Their last look at the catalog
    /// needs the open session, and tells whether what was read is still "at
    /// least" what the table has.
    private static func close(_ session: Session) async {
        session.gate.refuseWork()
        await BoundedReader.stopAll(of: session)
        session.gate.close()
        async let reading: Void = PlanConnections.reading.close(sessionID: session.id)
        await session.connection.close()
        await reading
        await session.tunnel?.close()
    }
}
