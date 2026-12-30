import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import Foundation
import Testing

@testable import BerryCore

/// A connection whose server session id a test sets, as a driver's
/// connection reports the one its server gave it.
private final class IdentifiedConnection: ServerSessionIdentifying, @unchecked Sendable {
    private let lock = NSLock()
    private var number: Int64?

    init(_ number: Int64?) { self.number = number }

    var serverSessionID: ServerSessionID? {
        lock.withLock { number.map { ServerSessionID($0) } }
    }

    func set(_ number: Int64?) {
        lock.withLock { self.number = number }
    }
}

private struct FixedRows: ActivityQuerying {
    let result: ActivityRows

    func rows(_ statement: String) async throws -> ActivityRows { result }
}

@Suite("Own server sessions")
struct OwnServerSessionsTests {
    private static let columns = ["pid", "user", "db", "state", "query", "seconds", "application"]

    private static func row(_ pid: Int64, application: String? = nil) -> [BerryValue] {
        [.int(pid), .text("app"), .text("shop"), .text("active"), .text("SELECT 1"), .int(3),
         application.map { .text($0) } ?? .null]
    }

    private static func sessions(
        _ rows: [[BerryValue]], own: [ServerSessionID: OwnSessionRole],
        applications: [String: OwnSessionRole] = OwnServerSessions.helperApplications
    ) async throws -> [SessionSnapshot] {
        let context = ActivityContext(
            querying: FixedRows(result: ActivityRows(columns: columns, rows: rows)),
            ownSessions: own, ownApplications: applications
        )
        return try await DialectActivityProvider(dialect: PostgresDialect()).snapshot(context).sessions
    }

    @Test func marksMetadataMainAndMCPRelayAsOwn() async throws {
        let registry = OwnServerSessions()
        let sessionID = UUID(), profileID = UUID()
        let main = IdentifiedConnection(11), metadata = IdentifiedConnection(12)
        let relay = IdentifiedConnection(13), elsewhere = IdentifiedConnection(14)
        await registry.register(main, role: .main, sessionID: sessionID, profileID: profileID)
        await registry.register(metadata, role: .metadata, sessionID: sessionID, profileID: profileID)
        // The relay opens by profile, with no app session.
        await registry.register(relay, role: .mcpRelay, sessionID: nil, profileID: profileID)
        await registry.register(elsewhere, role: .main, sessionID: UUID(), profileID: UUID())

        let roles = await registry.roles(sessionID: sessionID, profileID: profileID)
        #expect(roles == [
            ServerSessionID(11): .main, ServerSessionID(12): .metadata, ServerSessionID(13): .mcpRelay,
        ])

        let listed = try await Self.sessions((11...15).map { Self.row($0) }, own: roles)
        #expect(listed.map(\.ownRole) == [.main, .metadata, .mcpRelay, nil, nil])
        #expect(listed.map(\.isOwnSession) == [true, true, true, false, false])
        #expect(listed.prefix(3).allSatisfy { $0.ownRole?.isHeldByThisProcess == true })
    }

    /// A session opened without a saved profile is found by its app
    /// session only, and never through another session's missing profile.
    @Test func aSessionWithoutAProfileSharesNothingWithAnother() async {
        let registry = OwnServerSessions()
        let first = UUID(), second = UUID()
        let one = IdentifiedConnection(1), two = IdentifiedConnection(2)
        await registry.register(one, role: .main, sessionID: first, profileID: nil)
        await registry.register(two, role: .main, sessionID: second, profileID: nil)

        #expect(await registry.roles(sessionID: first, profileID: nil) == [ServerSessionID(1): .main])
    }

    /// A connection gets a new server session when it connects again, as
    /// the PostgreSQL driver does to switch database; the registry then
    /// names the new one and no longer the old, which the server may have
    /// given to someone else. A closed connection names none.
    @Test func mysqlReconnectUpdatesRegisteredID() async {
        let registry = OwnServerSessions()
        let sessionID = UUID()
        let connection = IdentifiedConnection(41)
        await registry.register(connection, role: .main, sessionID: sessionID, profileID: nil)
        #expect(await registry.roles(sessionID: sessionID, profileID: nil) == [ServerSessionID(41): .main])

        connection.set(77)
        #expect(await registry.roles(sessionID: sessionID, profileID: nil) == [ServerSessionID(77): .main])

        connection.set(nil)
        #expect(await registry.roles(sessionID: sessionID, profileID: nil).isEmpty)
    }

    @Test func aReleasedConnectionIsForgotten() async {
        let registry = OwnServerSessions()
        let sessionID = UUID()
        do {
            let connection = IdentifiedConnection(5)
            await registry.register(connection, role: .monitor, sessionID: sessionID, profileID: nil)
        }
        #expect(await registry.roles(sessionID: sessionID, profileID: nil).isEmpty)
    }

    /// The helper process is not in this process's registry, so its
    /// sessions are known by the name they give the server. The name is the
    /// client's own claim, so such a session is marked but not held to be
    /// this process's.
    @Test func helperSessionRecognisedByApplicationName() async throws {
        let listed = try await Self.sessions(
            [
                Self.row(21, application: OwnServerSessions.mcpApplicationName),
                Self.row(22, application: "psql"),
                Self.row(23, application: OwnServerSessions.mcpApplicationName),
                Self.row(24),
            ],
            own: [ServerSessionID(23): .mcpRelay]
        )

        #expect(listed.map(\.ownRole) == [.mcpHelper, nil, .mcpRelay, nil])
        #expect(listed[0].isOwnSession)
        #expect(listed[0].ownRole?.isHeldByThisProcess == false)
        #expect(OwnServerSessions.mcpApplicationName == "BerryDB MCP (read-only)")
    }

    @Test func aSideConnectionIsNamedAfterItsPurpose() {
        #expect(SideConnectionPurpose.metadata.applicationName == "BerryDB metadata")
        #expect(SideConnectionPurpose.monitor.applicationName == "BerryDB monitor")
        #expect(SideConnectionPurpose.plan.applicationName == "BerryDB plan")
        #expect(SideConnectionPurpose.diagram.applicationName == "BerryDB diagram")
        #expect(SideConnectionPurpose.diagram.ownRole == .diagram)
        #expect(SideConnectionPurpose.aiReadOnly.applicationName == "BerryDB AI (read-only)")
        #expect(SideConnectionPurpose.monitor.ownRole == .monitor)
        #expect(SideConnectionPurpose.reading.applicationName == "BerryDB reading")
        #expect(SideConnectionPurpose.reading.ownRole == .reading)
    }

    /// Every column the list names is read; a column the engine's list
    /// leaves out reads as absent.
    @Test func aListedRowBecomesASessionSnapshot() async throws {
        let columns = [
            "pid", "user", "db", "state", "query", "seconds", "application", "client", "session_start",
            "statement_start", "transaction_seconds",
        ]
        let full: [BerryValue] = [
            .int(4242), .text("alice"), .text("shop"), .text("idle in transaction"), .text("UPDATE t SET a = 1"),
            .int(12), .text("psql"), .text("10.0.0.5"), .text("1766400000.123456"), .double(1_766_400_100.5),
            .int(40),
        ]
        let context = ActivityContext(
            querying: FixedRows(result: ActivityRows(columns: columns, rows: [full])), ownSessions: [:]
        )
        let session = try #require(
            try await DialectActivityProvider(dialect: PostgresDialect()).snapshot(context).sessions.first
        )
        #expect(session.key == ServerSessionKey(id: ServerSessionID(4242), start: "1766400000.123456"))
        #expect(session.user == "alice")
        #expect(session.database == "shop")
        #expect(session.state == .idleInTransaction)
        #expect(session.rawState == "idle in transaction")
        #expect(session.query == "UPDATE t SET a = 1")
        #expect(session.statementAge == .seconds(12))
        #expect(session.transactionAge == .seconds(40))
        #expect(session.application == "psql")
        #expect(session.clientAddress == "10.0.0.5")
        #expect(session.statementStartedAt == Date(timeIntervalSince1970: 1_766_400_100.5))

        let sparse = ActivityContext(
            querying: FixedRows(result: ActivityRows(
                columns: ["pid", "user", "db", "state", "query", "seconds"],
                rows: [[.int(7), .text("root"), .null, .text("Sleep"), .null, .int(90)], [.null, .null, .null, .null, .null, .null]]
            )),
            ownSessions: [:]
        )
        let listed = try await DialectActivityProvider(dialect: MySQLDialect()).snapshot(sparse).sessions
        #expect(listed.count == 1)
        #expect(listed.first?.key == ServerSessionKey(id: ServerSessionID(7), start: nil))
        #expect(listed.first?.state == .idle)
        #expect(listed.first?.database == "")
        #expect(listed.first?.statementStartedAt == nil)
    }

    @Test func statesOfEveryEngineReadAsOneVocabulary() {
        #expect(SessionActivityState(rawState: "active") == .active)
        #expect(SessionActivityState(rawState: "idle") == .idle)
        #expect(SessionActivityState(rawState: "idle in transaction (aborted)") == .idleInTransaction)
        #expect(SessionActivityState(rawState: "Sleep") == .idle)
        #expect(SessionActivityState(rawState: "Query") == .active)
        #expect(SessionActivityState(rawState: "Daemon") == .background)
        #expect(SessionActivityState(rawState: "suspended") == .waiting)
        #expect(SessionActivityState(rawState: "running") == .active)
        #expect(SessionActivityState(rawState: "Waiting for table metadata lock") == .waiting)
        #expect(SessionActivityState(rawState: "Sending data") == .unknown)
        #expect(SessionActivityState(rawState: "") == .unknown)
    }

    /// The lists leave out only the connection that reads them, so every
    /// other session of the app is listed and marked.
    @Test func eachEnginesListLeavesOutOnlyItsOwnReader() throws {
        let mysql = try #require(MySQLDialect().processListSQL())
        #expect(mysql.contains("WHERE p.ID <> CONNECTION_ID()"))
        let postgres = try #require(PostgresDialect().processListSQL())
        #expect(postgres.contains("pid <> pg_backend_pid()"))
        for column in ["session_start", "statement_start", "application", "client", "transaction_seconds"] {
            #expect(postgres.contains("AS \(column)"), "\(column)")
        }
        #expect(postgres.contains("host(a.client_addr) AS client"))
        for column in ["statement_start", "client"] {
            #expect(mysql.contains("AS \(column)"), "\(column)")
        }
        let sqlServer = try #require(SQLServerDialect().processListSQL())
        #expect(sqlServer.contains("s.session_id <> @@SPID"))
        // `USER` is a reserved keyword of Transact-SQL, so the alias the
        // reader looks up as "user" is written between delimiters.
        #expect(sqlServer.contains("AS [user],"))
        for column in ["session_start", "statement_start", "application", "client"] {
            #expect(sqlServer.contains("AS \(column)"), "\(column)")
        }
    }

    // MARK: Opening

    @Test func theMainConnectionIsNamed() async throws {
        let server = OwnConnectionServer(), registry = OwnServerSessions()
        let manager = ConnectionManager(ownSessions: registry, driverType: OwnConnectionServer.driverType)
        let profileID = UUID()

        let session = try await manager.open(server.config(.postgres), profileID: profileID)

        #expect(server.configs.map(\.applicationName) == ["BerryDB"])
        #expect(await registry.roles(sessionID: session.id, profileID: nil) == [ServerSessionID(1): .main])
        #expect(await registry.roles(sessionID: UUID(), profileID: profileID) == [ServerSessionID(1): .main])
        await manager.close(session.id)
        #expect(await registry.roles(sessionID: session.id, profileID: profileID).isEmpty)
    }

    /// Everything else that connects for the session, the client tools
    /// included, starts from its config, and gives its own name.
    @Test func aNamedMainConnectionLeavesTheSessionConfigAlone() async throws {
        let server = OwnConnectionServer()
        let manager = ConnectionManager(ownSessions: OwnServerSessions(), driverType: OwnConnectionServer.driverType)
        let config = server.config(.postgres)

        let session = try await manager.open(config)

        #expect(session.config.applicationName == nil)
        #expect(session.effectiveConfig.applicationName == nil)
        // The driver got the profile's settings and the name, and no other
        // change.
        let dialed = try #require(server.configs.first)
        #expect(String(describing: dialed) == String(describing: config.withApplicationName("BerryDB")))
        await manager.close(session.id)
    }

    /// The name on the server is the client's own claim: any copy of the app
    /// sends "BerryDB", so it marks no session as this app's.
    @Test func theMainConnectionsNameAloneMarksNoSession() async throws {
        let listed = try await Self.sessions([Self.row(31, application: "BerryDB")], own: [:])

        #expect(listed.map(\.ownRole) == [nil])
    }

    /// The check of a profile's privileges has a connection of its own,
    /// which is not the main one of any session.
    @Test func aPrivilegeCheckIsNamedAndRegisteredAsOne() async throws {
        let server = OwnConnectionServer(), registry = OwnServerSessions()
        let manager = ConnectionManager(ownSessions: registry, driverType: OwnConnectionServer.driverType)
        let profileID = UUID()

        let session = try await manager.open(server.config(.mysql), profileID: profileID, role: .privilegeCheck)

        #expect(server.configs.map(\.applicationName) == ["BerryDB privilege check"])
        #expect(await registry.roles(sessionID: UUID(), profileID: profileID) == [ServerSessionID(1): .privilegeCheck])
        #expect(OwnSessionRole.privilegeCheck.isHeldByThisProcess)
        await manager.close(session.id)
    }

    /// What a statement of a person means follows the settings of its session.
    @Test(arguments: [
        (.metadata, true), (.diagram, true), (.backup, true), (.main, false), (.plan, false), (.aiReadOnly, false), (.reading, false),
        (.mcpRelay, false),
    ] as [(OwnSessionRole, Bool)])
    func onlyAConnectionThatReadsDefinitionsIsSetUpForThem(role: OwnSessionRole, isSetUp: Bool) async throws {
        let server = OwnConnectionServer()
        let driver = try #require(OwnConnectionServer.driverType(.mysql))
        _ = try await OwnConnection.open(
            server.config(.mysql), named: role.applicationName, role: role, sessionID: nil, profileID: nil,
            driver: driver, ownSessions: OwnServerSessions()
        )
        let connection = try #require(server.connections.first)
        #expect(await connection.readsDefinitionsWhole == isSetUp)
    }

    /// The setup is a statement on the server like any other, so the list
    /// marks the session while it runs.
    @Test func aSideConnectionIsRegisteredBeforeItsSetup() async throws {
        let registry = OwnServerSessions(), profileID = UUID()
        let seen = SeenRoles()
        let server = OwnConnectionServer { statement in
            await seen.add(registry.roles(sessionID: UUID(), profileID: profileID).values, during: statement)
        }

        let plans = PlanConnections(ownSessions: registry, driverType: OwnConnectionServer.driverType)
        try await plans.withLease(for: server.session(.sqlserver, profileID: profileID)) { _ in }
        #expect(await seen.roles["SET LOCK_TIMEOUT 5000"] == [.plan])
        await plans.closeAll()

        let assistant = ReadOnlyConnections(
            ownSessions: registry, driverType: OwnConnectionServer.driverType, clock: ManualTime().clock
        )
        await (try await assistant.lease(for: server.session(.postgres, profileID: profileID))).finish(failed: false)
        #expect(await seen.roles[OwnConnectionServer.readOnlySetup] == [.aiReadOnly])
        await assistant.closeAll()
    }

    /// A connection that fails its setup is closed, and the server may give
    /// its id to another session from then on.
    @Test func aConnectionThatFailsSetupIsNotListed() async throws {
        let registry = OwnServerSessions()
        let server = OwnConnectionServer { throw DriverError.queryFailed(message: "refused: \($0)", code: nil) }

        let planned = server.session(.sqlserver)
        let plans = PlanConnections(ownSessions: registry, driverType: OwnConnectionServer.driverType)
        await #expect(throws: PlanConnectionUnavailable.self) { try await plans.withLease(for: planned) { _ in } }
        #expect(await registry.roles(sessionID: planned.id, profileID: nil).isEmpty)

        let asked = server.session(.postgres)
        let assistant = ReadOnlyConnections(
            ownSessions: registry, driverType: OwnConnectionServer.driverType, clock: ManualTime().clock
        )
        await #expect(throws: ReadOnlyConnectionUnavailable.self) { _ = try await assistant.lease(for: asked) }
        #expect(await registry.roles(sessionID: asked.id, profileID: nil).isEmpty)

        #expect(server.connections.map(\.isClosed) == [true, true])
        await plans.closeAll()
        await assistant.closeAll()
    }

    @Test func aReadOnlyConnectionIsRegisteredInTheGivenRegistry() async throws {
        let server = OwnConnectionServer(), registry = OwnServerSessions()
        let session = server.session(.postgres)
        let pool = ReadOnlyConnections(ownSessions: registry, driverType: OwnConnectionServer.driverType, clock: ManualTime().clock)

        let lease = try await pool.lease(for: session)

        #expect(await registry.roles(sessionID: session.id, profileID: nil) == [ServerSessionID(1): .aiReadOnly])
        #expect(await OwnServerSessions.shared.roles(sessionID: session.id, profileID: nil).isEmpty)
        await lease.finish(failed: false)
        await pool.closeAll()
    }
}

/// The roles a registry answered while a statement ran.
private actor SeenRoles {
    private(set) var roles: [String: [OwnSessionRole]] = [:]

    func add(_ answered: some Collection<OwnSessionRole> & Sendable, during statement: String) {
        roles[statement] = Array(answered)
    }
}
